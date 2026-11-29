-- =====================================================================================================
-- FOR-233 (FOR-220 · Módulo Carteira) — SQL 2: carteira_obter e carteira_marcas_de
-- =====================================================================================================
-- Por quê
--   A tela /admin/carteiras/$id precisa (a) dos dados de UMA carteira sem listar todas e (b) das marcas/"na carteira
--   desde" da carteira aberta, inclusive quando o admin abre a carteira de OUTRO dono (carteira_marcas filtra pelo
--   usuário logado e mostra "—" nesse caso).
--
-- O QUE FAZ (uma transação; idempotente):
--   1. Pré-requisitos: FOR-222 (_carteira_guard, _carteira_acesso, _carteira_checa_lote), FOR-226 (classe
--      admin_ou_parceiro), FOR-229 (carteira_marcas com adicionado_em: o retorno novo é o mesmo).
--   2. carteira_obter(p_carteira_id uuid) → uma linha com as colunas de carteira_listar.
--   3. carteira_marcas_de(p_carteira_id uuid, p_incidente_ids uuid[]) → mesmo retorno de carteira_marcas, só daquela
--      carteira. Nome novo de propósito (sem overload de carteira_marcas: zero ambiguidade no PostgREST, e
--      carteira_marcas(uuid[]) — que o frontend no ar chama — fica intacta).
--      Acesso nas duas: guard (admin ou parceiro) na 1ª linha + _carteira_acesso (dono ou admin; carteira inexistente
--      também é 'forbidden'). Parceiro nunca vê carteira de terceiro.
--   4. EXECUTE: authenticated e service_role (sem PUBLIC/anon). Classe admin_ou_parceiro na FOR-221 (o teste
--      sql/2026-11-28_for221_2_teste_pos_aplicacao.sql passa a varrer as duas).
--   5. Auto-checagem. 6. notify pgrst (o PostgREST enxerga as funções novas no commit).
--
-- Ordem: depois da FOR-229 (em produção). Independente do SQL 1. Seguro antes do deploy do frontend (só cria).
-- Teste pós-aplicação: sql/2026-11-29_for232_233_teste_pos_aplicacao.sql.
-- Validação local: sql/sandbox/for232_233_validate_local.sh.
--
-- ROLLBACK. Copie as linhas entre os marcadores sem o prefixo "-- ":
-- ROLLBACK-BEGIN
-- begin;
-- set local role postgres;
-- set local lock_timeout = '15s';
-- drop function if exists public.carteira_obter(uuid);
-- drop function if exists public.carteira_marcas_de(uuid, uuid[]);
-- delete from for221_backup.classificacao where nome in ('carteira_obter', 'carteira_marcas_de');
-- notify pgrst, 'reload schema';
-- commit;
-- ROLLBACK-END
-- =====================================================================================================

begin;
set local role postgres;
set local lock_timeout = '15s';
set local statement_timeout = '60s';

-- ---------------------------------------------------------------------------------------------------
-- 1. Pré-requisitos
-- ---------------------------------------------------------------------------------------------------
do $for233_pre2$
begin
  if to_regprocedure('public._carteira_guard()') is null or to_regprocedure('public._carteira_acesso(uuid)') is null
     or to_regprocedure('public._carteira_checa_lote(uuid[])') is null or to_regclass('public.carteira_itens') is null then
    raise exception 'FOR-233: FOR-222 não aplicada (faltam _carteira_guard/_carteira_acesso/_carteira_checa_lote/carteira_itens).'
      using errcode = 'P0001';
  end if;
  if to_regclass('for221_backup.classificacao') is null
     or not exists (select 1 from for221_backup.classificacao where classe = 'admin_ou_parceiro') then
    raise exception 'FOR-233: FOR-226 não aplicada (classe admin_ou_parceiro ausente em for221_backup.classificacao).'
      using errcode = 'P0001';
  end if;
  if to_regprocedure('public.carteira_marcas(uuid[])') is null
     or pg_get_function_result('public.carteira_marcas(uuid[])'::regprocedure)
        <> 'TABLE(incidente_id uuid, carteira_id uuid, nome text, tipo text, adicionado_em timestamp with time zone)' then
    raise exception 'FOR-233: FOR-229 SQL 1 não aplicado (carteira_marcas sem adicionado_em).' using errcode = 'P0001';
  end if;
end
$for233_pre2$;

-- ---------------------------------------------------------------------------------------------------
-- 2. carteira_obter
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_obter(p_carteira_id uuid)
returns table (id uuid, owner_id uuid, nome text, qtd_itens bigint, qtd_incidentes bigint,
               created_at timestamptz, updated_at timestamptz)
language plpgsql
stable
security definer
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public._carteira_guard();
  perform public._carteira_acesso(p_carteira_id);   -- dono ou admin; inexistente/nulo → 'forbidden'

  -- FOR-233: mesmas colunas e contagens de carteira_listar
  return query
  select c.id, c.owner_id, c.nome,
         (select count(*) from public.carteira_itens ci where ci.carteira_id = c.id),
         (select count(*) from (
            select ci.incidente_id as iid from public.carteira_itens ci
             where ci.carteira_id = c.id and ci.tipo = 'incidente'
            union
            select i.id from public.carteira_itens ci
              join public.incidentes i on i.processo_id = ci.processo_id
             where ci.carteira_id = c.id and ci.tipo = 'processo'
          ) x),
         c.created_at, c.updated_at
    from public.carteiras c
   where c.id = p_carteira_id;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 3. carteira_marcas_de (mesma regra de carteira_marcas da FOR-229, filtrando pela carteira)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_marcas_de(p_carteira_id uuid, p_incidente_ids uuid[])
returns table (incidente_id uuid, carteira_id uuid, nome text, tipo text, adicionado_em timestamptz)
language plpgsql
stable
security definer
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public._carteira_guard();
  perform public._carteira_checa_lote(p_incidente_ids);
  perform public._carteira_acesso(p_carteira_id);   -- dono ou admin; inexistente/nulo → 'forbidden'

  -- FOR-233: uma linha por incidente desta carteira. Avulso e via processo → a data mais antiga, com o tipo desse
  -- item (empate: 'incidente').
  return query
  select m.incidente_id, m.carteira_id, m.nome, m.tipo, m.adicionado_em
    from (
      select distinct on (x.incidente_id)
             x.incidente_id, x.carteira_id, x.nome, x.tipo, x.adicionado_em
        from (
          select ci.incidente_id, c.id as carteira_id, c.nome, ci.tipo, ci.created_at as adicionado_em
            from public.carteira_itens ci
            join public.carteiras c on c.id = ci.carteira_id
           where c.id = p_carteira_id
             and ci.tipo = 'incidente'
             and ci.incidente_id = any(coalesce(p_incidente_ids, '{}'::uuid[]))
          union all
          select i.id, c.id, c.nome, ci.tipo, ci.created_at
            from public.incidentes i
            join public.carteira_itens ci on ci.tipo = 'processo' and ci.processo_id = i.processo_id
            join public.carteiras c on c.id = ci.carteira_id
           where c.id = p_carteira_id
             and i.id = any(coalesce(p_incidente_ids, '{}'::uuid[]))
        ) x
       order by x.incidente_id, x.adicionado_em nulls last, (x.tipo = 'processo')
    ) m
   order by m.incidente_id;
end;
$$;

revoke all on function public.carteira_obter(uuid), public.carteira_marcas_de(uuid, uuid[]) from public, anon;
grant execute on function public.carteira_obter(uuid), public.carteira_marcas_de(uuid, uuid[])
  to authenticated, service_role;

-- ---------------------------------------------------------------------------------------------------
-- 4. Classificação da FOR-221 (lida pelo teste for221_2: varredura do guard)
-- ---------------------------------------------------------------------------------------------------
insert into for221_backup.classificacao (nome, classe, motivo) values
  ('carteira_obter',     'admin_ou_parceiro', 'FOR-233: frontend src/lib/api/carteiras.ts (guard _carteira_guard)'),
  ('carteira_marcas_de', 'admin_ou_parceiro', 'FOR-233: frontend src/lib/api/carteiras.ts (guard _carteira_guard)')
on conflict (nome) do update set classe = excluded.classe, motivo = excluded.motivo;

-- ---------------------------------------------------------------------------------------------------
-- 5. Auto-checagem (qualquer falha desfaz tudo)
-- ---------------------------------------------------------------------------------------------------
do $for233_chk2$
declare
  v_txt text;
begin
  if pg_get_function_result('public.carteira_obter(uuid)'::regprocedure)
     <> 'TABLE(id uuid, owner_id uuid, nome text, qtd_itens bigint, qtd_incidentes bigint, created_at timestamp with time zone, updated_at timestamp with time zone)'
     or pg_get_function_result('public.carteira_obter(uuid)'::regprocedure)
        <> pg_get_function_result(to_regprocedure('public.carteira_listar(uuid,boolean)')) then
    raise exception 'FOR-233 check: retorno de carteira_obter difere de carteira_listar';
  end if;
  if pg_get_function_result('public.carteira_marcas_de(uuid,uuid[])'::regprocedure)
     <> pg_get_function_result('public.carteira_marcas(uuid[])'::regprocedure) then
    raise exception 'FOR-233 check: retorno de carteira_marcas_de difere de carteira_marcas';
  end if;
  if (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
        and proname in ('carteira_obter', 'carteira_marcas_de', 'carteira_marcas')) <> 3 then
    raise exception 'FOR-233 check: overload inesperado em carteira_obter/carteira_marcas_de/carteira_marcas';
  end if;
  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname in ('carteira_obter', 'carteira_marcas_de')
     and (not p.prosecdef or coalesce(p.proconfig, '{}') <> '{search_path=public}'
          or position('perform public._carteira_guard();' in p.prosrc) = 0
          or position('perform public._carteira_guard();' in p.prosrc) > position('_carteira_acesso' in p.prosrc)
          or has_function_privilege('anon', p.oid, 'execute')
          or exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0)
          or not has_function_privilege('authenticated', p.oid, 'execute')
          or not has_function_privilege('service_role', p.oid, 'execute'));
  if v_txt is not null then raise exception 'FOR-233 check: guard/atributos/EXECUTE errados em: %', v_txt; end if;
  if (select count(*) from for221_backup.classificacao
       where nome in ('carteira_obter', 'carteira_marcas_de') and classe = 'admin_ou_parceiro') <> 2 then
    raise exception 'FOR-233 check: classificação ausente';
  end if;
  raise notice 'FOR-233 SQL 2: ok';
end
$for233_chk2$;

notify pgrst, 'reload schema';

commit;
