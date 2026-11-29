-- =====================================================================================================
-- FOR-232 (FOR-220 · Módulo Carteira) — SQL 1: desativação de conta com efeito imediato
-- =====================================================================================================
-- Por quê
--   O admin desativa uma conta em /admin/usuarios com ban do Supabase Auth (auth.users.banned_until). O ban barra
--   login novo e renovação de sessão; um JWT já emitido continuaria valendo até expirar (até ~1 h). Decisão de
--   2026-11-29 (FOR-232): corte imediato. Os helpers de papel passam a negar quando a conta do auth.uid() está
--   desativada, além de conferir o claim do JWT.
--
-- O QUE FAZ (uma transação; idempotente — pode rodar de novo):
--   1. Pré-requisitos (FOR-221, FOR-222, coluna auth.users.banned_until) e drift: o corpo de is_admin(),
--      is_admin_or_crawler() e is_parceiro() tem de ser o dos arquivos da FOR-221/FOR-222 (md5) ou o desta versão.
--      Qualquer outro texto aborta sem alterar nada.
--   2. Backup das definições em for221_backup.for232_funcoes (só na 1ª execução).
--   3. public._conta_desativada(): exists em auth.users por PK (id = auth.uid() and banned_until > now()).
--      Sem auth.uid() (service_role, pg_cron, SQL Editor) → false. EXECUTE só service_role: os helpers são
--      security definer do postgres e chamam como dono.
--   4. is_admin(), is_parceiro(), is_admin_or_crawler(): create or replace (mesma assinatura, stable, security
--      definer, search_path, ACL). CASE garante curto-circuito: o lookup só roda quando o claim já daria acesso.
--      service_role continua sempre admin. is_admin_or_parceiro() e os assert_* / _carteira_guard() não mudam de
--      texto: chamam estes três e herdam a regra. is_internal_call() não muda (cron e triggers seguem passando).
--   5. Classificação da FOR-221: _conta_desativada = helper.
--   6. Auto-checagem.
--
-- Custo: as policies das 13 tabelas usam (select public.is_admin_or_crawler()) → InitPlan, avaliado 1x por
--   statement; o lookup por PK entra 1x por statement, não por linha (conferido com EXPLAIN e
--   pg_stat_user_functions no sandbox).
--
-- Ordem: depois de FOR-221/FOR-222 (em produção). Antes ou depois do SQL 2 (independentes).
--   Seguro antes do deploy do frontend: nenhuma assinatura muda.
-- Teste pós-aplicação: sql/2026-11-29_for232_233_teste_pos_aplicacao.sql.
-- Validação local: sql/sandbox/for232_233_validate_local.sh.
--
-- ROLLBACK. Copie as linhas entre os marcadores sem o prefixo "-- " (o do SQL 2 antes, se ele foi aplicado):
-- ROLLBACK-BEGIN
-- begin;
-- set local role postgres;
-- set local lock_timeout = '15s';
-- do $for232_rb1$
-- declare
--   r record;
-- begin
--   if to_regclass('for221_backup.for232_funcoes') is null
--      or (select count(*) from for221_backup.for232_funcoes) <> 3 then
--     raise exception 'FOR-232 rollback SQL 1: backup for221_backup.for232_funcoes ausente ou incompleto; nada foi alterado';
--   end if;
--   -- mesma assinatura: create or replace mantém a ACL. Restaura ANTES de apagar o helper (corpo sql não cria dependência).
--   for r in select * from for221_backup.for232_funcoes order by assinatura loop
--     execute r.def;
--   end loop;
--   drop function if exists public._conta_desativada();
--   delete from for221_backup.classificacao where nome = '_conta_desativada';
--   raise notice 'FOR-232 rollback SQL 1: ok';
-- end
-- $for232_rb1$;
-- commit;
-- ROLLBACK-END
-- =====================================================================================================

begin;
set local role postgres;   -- objetos novos com dono postgres (mesmo padrão da FOR-221/FOR-222)
set local lock_timeout = '15s';
set local statement_timeout = '60s';

-- ---------------------------------------------------------------------------------------------------
-- 1. Pré-requisitos e drift
-- ---------------------------------------------------------------------------------------------------
do $for232_pre1$
declare
  r    record;
  v_fn regprocedure;
begin
  if to_regprocedure('public.is_admin()') is null or to_regprocedure('public.is_admin_or_crawler()') is null
     or to_regclass('for221_backup.classificacao') is null then
    raise exception 'FOR-232: FOR-221 não aplicada (faltam is_admin()/is_admin_or_crawler()/for221_backup.classificacao).'
      using errcode = 'P0001';
  end if;
  if to_regprocedure('public.is_parceiro()') is null or to_regprocedure('public.is_admin_or_parceiro()') is null then
    raise exception 'FOR-232: FOR-222 não aplicada (faltam is_parceiro()/is_admin_or_parceiro()).' using errcode = 'P0001';
  end if;
  if not exists (select 1 from pg_attribute
                  where attrelid = to_regclass('auth.users') and attname = 'banned_until' and not attisdropped) then
    raise exception 'FOR-232: auth.users.banned_until não existe.' using errcode = 'P0001';
  end if;
  for r in select * from (values
      ('public.is_admin()',            '854eed82c31fe1d7502cf326befc33b2', '271279e08ababa7bec988893625770a3'),
      ('public.is_admin_or_crawler()', 'aa4f3e78c24bc00fe3beafbb02f9ffe9', '5f6b40323d950023031706325a208129'),
      ('public.is_parceiro()',         '9453e27a39b772b3e29b576291d6e04b', '94a8e74fbd03cfa04b2b1bbc18d9476a')
    ) as t(fn, md5_vivo, md5_novo)
  loop
    v_fn := to_regprocedure(r.fn);
    if (select md5(prosrc) from pg_proc where oid = v_fn) not in (r.md5_vivo, r.md5_novo) then
      raise exception 'FOR-232: % mudou desde a FOR-221/FOR-222 (md5 do corpo diferente do esperado e desta versão). Reveja antes de aplicar; nada foi alterado.', r.fn
        using errcode = 'P0001';
    end if;
  end loop;
end
$for232_pre1$;

-- ---------------------------------------------------------------------------------------------------
-- 2. Backup (só a 1ª execução grava: o corpo novo contém 'FOR-232')
-- ---------------------------------------------------------------------------------------------------
create table if not exists for221_backup.for232_funcoes (
  assinatura text primary key,
  nome       text not null,
  def        text not null,
  prosrc     text not null,
  acl        aclitem[],
  backup_em  timestamptz not null default now()
);
revoke all on table for221_backup.for232_funcoes from public, anon, authenticated;

insert into for221_backup.for232_funcoes (assinatura, nome, def, prosrc, acl)
select p.oid::regprocedure::text, p.proname, pg_get_functiondef(p.oid), p.prosrc, p.proacl
  from pg_proc p
 where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
   and p.proname in ('is_admin', 'is_admin_or_crawler', 'is_parceiro')
   and position('FOR-232' in p.prosrc) = 0
on conflict (assinatura) do nothing;

-- ---------------------------------------------------------------------------------------------------
-- 3. Helper: conta desativada (ban do Supabase Auth)
-- ---------------------------------------------------------------------------------------------------
create or replace function public._conta_desativada()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  /* FOR-232: lookup por PK; sem auth.uid() (service_role, cron, SQL Editor) → false */
  select exists (select 1 from auth.users u where u.id = auth.uid() and u.banned_until > now())
$$;

revoke all on function public._conta_desativada() from public, anon, authenticated;
grant execute on function public._conta_desativada() to service_role;

-- ---------------------------------------------------------------------------------------------------
-- 4. Helpers de papel (mesma assinatura e atributos; create or replace mantém a ACL)
-- ---------------------------------------------------------------------------------------------------
-- Admin = service_role (edge/server functions) OU app_metadata.role 'admin' com a conta ativa.
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  /* FOR-232: conta desativada (auth.users.banned_until) perde o papel na hora */
  select case
           when coalesce(auth.jwt() ->> 'role', '') = 'service_role' then true
           when coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'admin' then not public._conta_desativada()
           else false
         end
$$;

create or replace function public.is_admin_or_crawler()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  /* FOR-232: conta desativada (auth.users.banned_until) perde o papel na hora */
  select case
           when public.is_admin() then true
           when coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'crawler' then not public._conta_desativada()
           else false
         end
$$;

create or replace function public.is_parceiro()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  /* FOR-232: conta desativada (auth.users.banned_until) perde o papel na hora */
  select case
           when coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'parceiro' then not public._conta_desativada()
           else false
         end
$$;

-- ---------------------------------------------------------------------------------------------------
-- 5. Classificação da FOR-221
-- ---------------------------------------------------------------------------------------------------
insert into for221_backup.classificacao (nome, classe, motivo) values
  ('_conta_desativada', 'helper', 'FOR-232: só service_role (chamada pelos helpers de papel)')
on conflict (nome) do update set classe = excluded.classe, motivo = excluded.motivo;

-- ---------------------------------------------------------------------------------------------------
-- 6. Auto-checagem (qualquer falha desfaz tudo)
-- ---------------------------------------------------------------------------------------------------
do $for232_chk1$
declare
  v_txt text;
begin
  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.proname in ('is_admin', 'is_admin_or_crawler', 'is_parceiro', 'is_admin_or_parceiro', '_conta_desativada')
     and (not p.prosecdef or p.provolatile <> 's' or p.prorettype <> 'boolean'::regtype or p.pronargs <> 0
          or coalesce(p.proconfig, '{}') <> '{search_path=public}'
          or has_function_privilege('anon', p.oid, 'execute')
          or not has_function_privilege('service_role', p.oid, 'execute')
          or has_function_privilege('authenticated', p.oid, 'execute') <> (p.proname <> '_conta_desativada'));
  if v_txt is not null then raise exception 'FOR-232 check: atributos/EXECUTE inesperados em: %', v_txt; end if;

  if (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
        and proname in ('is_admin', 'is_admin_or_crawler', 'is_parceiro')) <> 3 then
    raise exception 'FOR-232 check: overload inesperado nos helpers';
  end if;
  if (select string_agg(md5(prosrc), ',' order by proname) from pg_proc
       where pronamespace = 'public'::regnamespace and proname in ('is_admin', 'is_admin_or_crawler', 'is_parceiro'))
     <> '271279e08ababa7bec988893625770a3,5f6b40323d950023031706325a208129,94a8e74fbd03cfa04b2b1bbc18d9476a' then
    raise exception 'FOR-232 check: md5 das versões novas difere do registrado no drift (seção 1); a reaplicação abortaria';
  end if;
  if (select count(*) from for221_backup.for232_funcoes) <> 3 then
    raise exception 'FOR-232 check: backup incompleto em for221_backup.for232_funcoes';
  end if;
  raise notice 'FOR-232 SQL 1: ok';
end
$for232_chk1$;

commit;
