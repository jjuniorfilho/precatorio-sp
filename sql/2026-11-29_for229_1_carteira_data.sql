-- =====================================================================================================
-- FOR-229 (FOR-220 · Módulo Carteira) — SQL 1: data "na carteira desde"
-- =====================================================================================================
-- Por quê
--   A tela da carteira mostra desde quando cada item está NELA (decisão de 2026-11-29, plan.md da FOR-220, fase 6).
--   A data é carteira_itens.created_at, que já existe.
--
-- O QUE FAZ (uma transação; idempotente):
--   1. Pré-requisitos (FOR-222) e drift: md5 do corpo de cada função igual ao vivo de 2026-11-29 ou ao desta
--      versão (reaplicação). Qualquer outro aborta sem alterar nada.
--   2. Backup das definições vivas em for221_backup.for229_funcoes (só na 1ª execução).
--   3. carteira_marcas(uuid[]) ganha a coluna adicionado_em (última). Contrato: UMA linha por incidente × carteira.
--      Incidente coberto na mesma carteira como avulso E via processo → adicionado_em = a data mais antiga, e
--      tipo = o do item mais antigo (empate: 'incidente'). O tipo de retorno muda, então é drop + create +
--      grants (authenticated, service_role; sem anon), como antes.
--   4. carteira_mover_item: no resultado 'movido' o item passa a ter created_at = now() (a data é "desde quando
--      está NESTA carteira"). Em 'ja_existia_no_destino' o item do destino continua com a data dele.
--      Mesma assinatura: create or replace mantém a ACL.
--   5. Auto-checagem.
--
-- Ordem: depois da FOR-222 (sql/2026-11-28_for220_1 e _2). Independente dos SQL 2/2b desta issue.
-- Teste pós-aplicação: sql/2026-11-29_for229_teste_pos_aplicacao.sql. Validação local: sql/sandbox/for229_validate_local.sh.
--
-- ROLLBACK. Copie as linhas entre os marcadores sem o prefixo "-- ":
-- ROLLBACK-BEGIN
-- begin;
-- set local role postgres;
-- set local lock_timeout = '15s';
-- do $for229_rb1$
-- declare
--   r record;
-- begin
--   if to_regclass('for221_backup.for229_funcoes') is null
--      or (select count(*) from for221_backup.for229_funcoes) <> 2 then
--     raise exception 'FOR-229 rollback SQL 1: backup for221_backup.for229_funcoes ausente ou incompleto; nada foi alterado';
--   end if;
--   drop function if exists public.carteira_marcas(uuid[]);   -- tipo de retorno diferente: create or replace não serve
--   for r in select * from for221_backup.for229_funcoes order by assinatura loop
--     execute r.def;
--   end loop;
--   -- ACL de antes, a partir do backup (drop + create perdeu a de carteira_marcas)
--   revoke all on function public.carteira_marcas(uuid[]) from public, anon, authenticated, service_role;
--   for r in select a.grantee::regrole::text as grantee
--              from for221_backup.for229_funcoes b cross join lateral aclexplode(b.acl) a
--             where b.nome = 'carteira_marcas' and a.privilege_type = 'EXECUTE' and a.grantee <> 0
--   loop
--     execute format('grant execute on function public.carteira_marcas(uuid[]) to %I', r.grantee);
--   end loop;
--   raise notice 'FOR-229 rollback SQL 1: ok';
-- end
-- $for229_rb1$;
-- commit;
-- ROLLBACK-END
--   (datas regravadas por um mover depois da aplicação não voltam: é a semântica decidida.)
-- =====================================================================================================

begin;
set local role postgres;
set local lock_timeout = '15s';
set local statement_timeout = '60s';

-- ---------------------------------------------------------------------------------------------------
-- 1. Pré-requisitos e drift
-- ---------------------------------------------------------------------------------------------------
do $for229_pre1$
declare
  r    record;
  v_fn regprocedure;
begin
  if to_regclass('public.carteira_itens') is null or to_regprocedure('public._carteira_guard()') is null then
    raise exception 'FOR-229: FOR-222 não aplicada (faltam carteira_itens/_carteira_guard). Aplique sql/2026-11-28_for220_1 e _2 antes.'
      using errcode = 'P0001';
  end if;
  if to_regnamespace('for221_backup') is null then
    raise exception 'FOR-229: schema for221_backup não existe (FOR-221 não aplicada).' using errcode = 'P0001';
  end if;
  for r in select * from (values
      ('public.carteira_marcas(uuid[])',          'a356d8b3d55440550a171fe8248533e3', '9f30f3a996a0b2cca1fd3d55eec94faa'),
      ('public.carteira_mover_item(uuid,uuid)',   'da94d2214586189380c937a2a84c637d', '329fb17b5edffeeac96f5b2d8cf64841')
    ) as t(fn, md5_vivo, md5_novo)
  loop
    v_fn := to_regprocedure(r.fn);
    if v_fn is null then
      raise exception 'FOR-229: % não existe. Drift; nada foi alterado.', r.fn using errcode = 'P0001';
    end if;
    if (select md5(prosrc) from pg_proc where oid = v_fn) not in (r.md5_vivo, r.md5_novo) then
      raise exception 'FOR-229: % mudou desde 2026-11-29 (md5 do corpo diferente do vivo e desta versão). Reveja antes de aplicar; nada foi alterado.', r.fn
        using errcode = 'P0001';
    end if;
  end loop;
end
$for229_pre1$;

-- ---------------------------------------------------------------------------------------------------
-- 2. Backup (só a 1ª execução grava: o corpo novo contém 'FOR-229')
-- ---------------------------------------------------------------------------------------------------
create table if not exists for221_backup.for229_funcoes (
  assinatura text primary key,
  nome       text not null,
  def        text not null,
  prosrc     text not null,
  acl        aclitem[],
  backup_em  timestamptz not null default now()
);
revoke all on table for221_backup.for229_funcoes from public, anon, authenticated;

insert into for221_backup.for229_funcoes (assinatura, nome, def, prosrc, acl)
select p.oid::regprocedure::text, p.proname, pg_get_functiondef(p.oid), p.prosrc, p.proacl
  from pg_proc p
 where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
   and p.proname in ('carteira_marcas', 'carteira_mover_item')
   and position('FOR-229' in p.prosrc) = 0
on conflict (assinatura) do nothing;

-- ---------------------------------------------------------------------------------------------------
-- 3. carteira_marcas (+ adicionado_em; 1 linha por incidente × carteira)
-- ---------------------------------------------------------------------------------------------------
drop function if exists public.carteira_marcas(uuid[]);

create function public.carteira_marcas(p_incidente_ids uuid[])
returns table (incidente_id uuid, carteira_id uuid, nome text, tipo text, adicionado_em timestamptz)
language plpgsql
stable
security definer
set search_path = public
as $$
#variable_conflict use_column
declare
  v_uid uuid := auth.uid();
begin
  perform public._carteira_guard();
  perform public._carteira_checa_lote(p_incidente_ids);
  if v_uid is null then
    return;
  end if;

  -- FOR-229: uma linha por incidente × carteira. Avulso e via processo na mesma carteira → a data mais antiga,
  -- com o tipo desse item (empate: 'incidente').
  return query
  select m.incidente_id, m.carteira_id, m.nome, m.tipo, m.adicionado_em
    from (
      select distinct on (x.incidente_id, x.carteira_id)
             x.incidente_id, x.carteira_id, x.nome, x.tipo, x.adicionado_em
        from (
          select ci.incidente_id, c.id as carteira_id, c.nome, ci.tipo, ci.created_at as adicionado_em
            from public.carteira_itens ci
            join public.carteiras c on c.id = ci.carteira_id
           where c.owner_id = v_uid
             and ci.tipo = 'incidente'
             and ci.incidente_id = any(coalesce(p_incidente_ids, '{}'::uuid[]))
          union all
          select i.id, c.id, c.nome, ci.tipo, ci.created_at
            from public.incidentes i
            join public.carteira_itens ci on ci.tipo = 'processo' and ci.processo_id = i.processo_id
            join public.carteiras c on c.id = ci.carteira_id
           where c.owner_id = v_uid
             and i.id = any(coalesce(p_incidente_ids, '{}'::uuid[]))
        ) x
       order by x.incidente_id, x.carteira_id, x.adicionado_em nulls last, (x.tipo = 'processo')
    ) m
   order by m.incidente_id, m.nome, m.carteira_id;
end;
$$;

revoke all on function public.carteira_marcas(uuid[]) from public, anon;
grant execute on function public.carteira_marcas(uuid[]) to authenticated, service_role;

-- ---------------------------------------------------------------------------------------------------
-- 4. carteira_mover_item (texto vivo; só o update do ramo 'movido' muda)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_mover_item(p_item_id uuid, p_destino uuid)
returns text
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_item        record;
  v_carteira    uuid;
  v_owner_orig  uuid;
  v_owner_dest  uuid;
  v_max         int;
  v_atual       int;
begin
  perform public._carteira_guard();

  select ci.carteira_id into v_carteira from public.carteira_itens ci where ci.id = p_item_id;
  if v_carteira is null then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_owner_orig := public._carteira_acesso(v_carteira);
  v_owner_dest := public._carteira_acesso(p_destino);

  if v_carteira = p_destino then
    return 'mesma_carteira';
  end if;

  -- locks em ordem fixa (evita deadlock entre dois movers cruzados)
  if v_owner_orig::text <= v_owner_dest::text then
    perform public._carteira_lock(v_owner_orig);
    if v_owner_dest <> v_owner_orig then perform public._carteira_lock(v_owner_dest); end if;
  else
    perform public._carteira_lock(v_owner_dest);
    perform public._carteira_lock(v_owner_orig);
  end if;

  -- trava as carteiras ANTES do item (mesma ordem do cascade de um carteira_excluir concorrente: carteira → item),
  -- evitando deadlock excluir × mover; carteira apagada no meio do caminho vira 'conflito' em vez de 23503
  if (select count(*) from (select 1 from public.carteiras c where c.id in (v_carteira, p_destino)
                             order by c.id for update) x) < 2 then
    raise exception 'conflito' using errcode = '40001';
  end if;

  select ci.* into v_item from public.carteira_itens ci where ci.id = p_item_id for update;
  if not found or v_item.carteira_id <> v_carteira then
    raise exception 'conflito' using errcode = '40001';
  end if;

  -- o item do destino fica como está (com a data dele): ele já estava lá
  if exists (select 1 from public.carteira_itens d
              where d.carteira_id = p_destino and d.tipo = v_item.tipo
                and d.processo_id is not distinct from v_item.processo_id
                and d.incidente_id is not distinct from v_item.incidente_id) then
    delete from public.carteira_itens where id = p_item_id;
    update public.carteiras set updated_at = now() where id in (v_carteira, p_destino);
    return 'ja_existia_no_destino';
  end if;

  if v_owner_dest <> v_owner_orig then
    select l.max_itens into v_max from public._carteira_limites(v_owner_dest) l;
    if v_max is not null then
      select count(*) into v_atual
        from public.carteira_itens ci join public.carteiras c on c.id = ci.carteira_id
       where c.owner_id = v_owner_dest;
      if v_atual + 1 > v_max then
        raise exception 'limite_itens' using errcode = 'P0001',
          detail = greatest(v_max - v_atual, 0)::text, hint = v_max::text;
      end if;
    end if;
  end if;

  -- FOR-229: created_at = data de entrada NESTA carteira
  update public.carteira_itens set carteira_id = p_destino, created_at = now() where id = p_item_id;
  update public.carteiras set updated_at = now() where id in (v_carteira, p_destino);
  return 'movido';
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 5. Auto-checagem
-- ---------------------------------------------------------------------------------------------------
do $for229_chk1$
declare
  v_acl text;
begin
  if pg_get_function_result('public.carteira_marcas(uuid[])'::regprocedure)
     <> 'TABLE(incidente_id uuid, carteira_id uuid, nome text, tipo text, adicionado_em timestamp with time zone)' then
    raise exception 'FOR-229: retorno de carteira_marcas inesperado: %',
      pg_get_function_result('public.carteira_marcas(uuid[])'::regprocedure);
  end if;
  foreach v_acl in array array['public.carteira_marcas(uuid[])', 'public.carteira_mover_item(uuid,uuid)'] loop
    if has_function_privilege('anon', v_acl::regprocedure, 'execute')
       or not has_function_privilege('authenticated', v_acl::regprocedure, 'execute')
       or not has_function_privilege('service_role', v_acl::regprocedure, 'execute') then
      raise exception 'FOR-229: ACL inesperada em %', v_acl;
    end if;
  end loop;
  if (select string_agg(md5(prosrc), ',' order by proname) from pg_proc
       where pronamespace = 'public'::regnamespace and proname in ('carteira_marcas', 'carteira_mover_item'))
     <> '9f30f3a996a0b2cca1fd3d55eec94faa,329fb17b5edffeeac96f5b2d8cf64841' then
    raise exception 'FOR-229: md5 das versões novas difere do registrado no drift (seção 1); a reaplicação abortaria';
  end if;
  if (select count(*) from for221_backup.for229_funcoes) <> 2 then
    raise exception 'FOR-229: backup incompleto em for221_backup.for229_funcoes';
  end if;
  raise notice 'FOR-229 SQL 1: ok';
end
$for229_chk1$;

commit;
