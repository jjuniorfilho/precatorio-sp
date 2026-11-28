-- =====================================================================================================
-- FOR-222 (FOR-220 · Módulo Carteira) — SQL 1 de 4: tabelas, RLS e helpers de papel
-- =====================================================================================================
-- Por quê
--   O módulo Carteira cria dado POR USUÁRIO pela primeira vez: carteiras privadas de processos/incidentes
--   e limites por login. Também introduz o papel 'parceiro' (app_metadata.role). Este arquivo cria só a
--   base; as RPCs ficam no SQL 2 (2026-11-28_for220_2_carteiras_rpcs.sql).
--   Especificação: .claude/sessions/for-220-modulo-carteira/architecture.md §2 e §3.
--
-- Modelo de acesso
--   As 3 tabelas têm RLS ligado e NENHUMA policy, e nenhum privilégio para anon/authenticated.
--   Leitura e escrita só pelas RPCs security definer do SQL 2. usuarios_limites é escrita pela
--   server function de usuários (service_role, que mantém o acesso padrão do Supabase).
--
-- ⚠️ DEPENDÊNCIA: FOR-221 aplicada ANTES.
--   is_admin_or_parceiro() chama public.is_admin(), criada pela FOR-221
--   (sql/2026-11-28_for221_1_revoke_e_guards.sql). Se ela não existir, este script ABORTA logo no início
--   com uma mensagem clara, sem criar nada.
--
-- Ordem de aplicação (SQL Editor, um por vez): FOR-221 → este arquivo → for220_2 → (fase 3: for220_3/4).
-- Validação local: sql/sandbox/for220_validate_local.sh (Postgres descartável; nada em produção).
--
-- Conferência pós-aplicação (só leitura):
--   select tablename, rowsecurity from pg_tables where tablename in ('carteiras','carteira_itens','usuarios_limites');
--   select has_table_privilege('authenticated','public.carteiras','select');            -- false
--   select has_function_privilege('anon','public.is_admin_or_parceiro()','execute');    -- false
--
-- ROLLBACK (apaga TODAS as carteiras e limites; rodar o rollback do SQL 2 antes, se ele foi aplicado):
--   begin;
--   drop table if exists public.carteira_itens;
--   drop table if exists public.carteiras;
--   drop table if exists public.usuarios_limites;
--   drop function if exists public.is_admin_or_parceiro();
--   drop function if exists public.is_parceiro();
--   commit;
-- =====================================================================================================

begin;
set local role postgres;   -- objetos novos com dono postgres (mesmo padrão da FOR-221)
set local lock_timeout = '15s';

-- ---------------------------------------------------------------------------------------------------
-- 0. Pré-requisito: FOR-221
-- ---------------------------------------------------------------------------------------------------
do $$
begin
  if to_regprocedure('public.is_admin()') is null then
    raise exception 'FOR-222: public.is_admin() não existe. Aplique a FOR-221 (sql/2026-11-28_for221_1_revoke_e_guards.sql) antes deste arquivo.'
      using errcode = 'P0001';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 1. Tabelas (architecture §2)
-- ---------------------------------------------------------------------------------------------------
create table public.carteiras (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null references auth.users(id) on delete cascade,
  nome       text not null check (length(btrim(nome)) between 1 and 80),
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
create unique index carteiras_owner_nome_uidx on public.carteiras (owner_id, lower(btrim(nome)));

create table public.carteira_itens (
  id           uuid primary key default gen_random_uuid(),
  carteira_id  uuid not null references public.carteiras(id) on delete cascade,
  tipo         text not null check (tipo in ('processo', 'incidente')),
  processo_id  uuid references public.processos(id) on delete cascade,
  incidente_id uuid references public.incidentes(id) on delete cascade,
  created_at   timestamptz default now(),
  constraint carteira_itens_tipo_alvo_chk check (
       (tipo = 'processo'  and processo_id  is not null and incidente_id is null)
    or (tipo = 'incidente' and incidente_id is not null and processo_id  is null)
  )
);
create unique index carteira_itens_processo_uidx  on public.carteira_itens (carteira_id, processo_id)  where tipo = 'processo';
create unique index carteira_itens_incidente_uidx on public.carteira_itens (carteira_id, incidente_id) where tipo = 'incidente';
-- Índices NÃO parciais de propósito (desvio consciente do §2 da FOR-220, que os previa parciais): o DELETE em
-- cascata que o Postgres dispara a partir de processos/incidentes é "where incidente_id = $1", sem o predicado
-- tipo=..., e o planner não usa índice parcial ali → seq scan em carteira_itens a cada processo/incidente
-- apagado (merges de legado, limpezas). Os índices cheios servem às marcas e aos merges do mesmo jeito.
create index carteira_itens_processo_idx  on public.carteira_itens (processo_id);    -- FK cascade + marca na grid + merges
create index carteira_itens_incidente_idx on public.carteira_itens (incidente_id);   -- idem

create table public.usuarios_limites (
  user_id       uuid primary key references auth.users(id) on delete cascade,
  max_carteiras int null check (max_carteiras >= 0),   -- null = sem limite
  max_itens     int null check (max_itens >= 0),       -- null = sem limite
  updated_at    timestamptz default now()
);

-- ---------------------------------------------------------------------------------------------------
-- 2. RLS sem policy + revoke (acesso só por RPC security definer)
-- ---------------------------------------------------------------------------------------------------
alter table public.carteiras        enable row level security;
alter table public.carteira_itens   enable row level security;
alter table public.usuarios_limites enable row level security;

revoke all on table public.carteiras, public.carteira_itens, public.usuarios_limites
  from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------------
-- 3. Helpers de papel (architecture §3)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.is_parceiro()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'parceiro'
$$;

create or replace function public.is_admin_or_parceiro()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.is_admin() or public.is_parceiro()
$$;

revoke all on function public.is_parceiro(), public.is_admin_or_parceiro() from public, anon, authenticated;
grant execute on function public.is_parceiro(), public.is_admin_or_parceiro() to authenticated, service_role;

commit;
