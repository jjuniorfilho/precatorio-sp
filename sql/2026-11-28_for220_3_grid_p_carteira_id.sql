-- =====================================================================================================
-- FOR-226 (FOR-220 · Módulo Carteira) — SQL 3 de 4: grid com p_carteira_id + guard admin-ou-parceiro
-- =====================================================================================================
-- Por quê
--   A tela de carteira reusa a grid Processo × Incidente filtrada pelos incidentes da carteira, e o papel
--   'parceiro' passa a usar a grid, o contador e os dois combos de ente devedor.
--   Especificação: .claude/sessions/for-220-modulo-carteira/architecture.md §3 e §5;
--   detalhe: .claude/sessions/for-226-carteira-grid-merges/architecture.md.
--
-- O QUE FAZ (uma transação; idempotente — pode rodar de novo):
--   1. Confere pré-requisitos (FOR-221 e FOR-222 aplicadas) e drift: cada função a recriar tem de estar igual à
--      definição viva capturada em 2026-11-28 (md5 do corpo, ver sql/sandbox/for226_live_defs/README.md) ou à
--      desta versão (reaplicação). Se alguém mudou a função por outro caminho, ABORTA sem sobrescrever.
--   2. Backup das definições vivas em for221_backup.for226_funcoes (só na 1ª execução).
--   3. Helpers: assert_admin_or_parceiro() (mesmo padrão dos assert_* da FOR-221, aceita chamada interna) e
--      _carteira_incidente_ids(uuid) (avulsos ∪ incidentes dos processos inteiros). Os dois só para service_role.
--   4. buscar_processos_incidente / contar_processos_incidente: novo parâmetro p_carteira_id uuid default null (no
--      fim). Mudar a lista de parâmetros cria outra função no Postgres, então: drop da assinatura antiga + create +
--      grants. RETURNS TABLE idêntico. Com p_carteira_id nulo, o SQL dinâmico gerado é byte a byte o de antes.
--      O frontend chama por parâmetros nomeados: segue compatível.
--   5. partes_passivas_mais_comuns / partes_passivas_buscar: só a linha do guard muda (continuam language sql).
--   6. for221_backup.classificacao: classe nova 'admin_ou_parceiro' para as 4 funções acima (o teste
--      sql/2026-11-28_for221_2_teste_pos_aplicacao.sql reconhece a classe nova).
--   7. Auto-checagem: qualquer invariante quebrada desfaz tudo.
--   8. notify pgrst, 'reload schema': o PostgREST passa a enxergar a assinatura nova assim que a transação fecha.
--
-- ORDEM DE APLICAÇÃO (SQL Editor, um por vez):
--   FOR-222: sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql → sql/2026-11-28_for220_2_carteiras_rpcs.sql
--   → ESTE arquivo → sql/2026-11-28_for220_4_merges_repontam_carteira.sql
--   → sql/2026-11-28_for220_3e4_teste_pos_aplicacao.sql e sql/2026-11-28_for221_2_teste_pos_aplicacao.sql
--     (os dois terminam em RAISE EXCEPTION de propósito: a mensagem é o relatório).
--
-- Validação local: sql/sandbox/for226_validate_local.sh (Postgres descartável).
--
-- ROLLBACK (rodar o rollback do SQL 4 antes, se ele foi aplicado; e este antes de qualquer rollback da FOR-221,
-- porque o for221_9 não acha as assinaturas novas de buscar/contar). Copie as linhas entre os marcadores sem o
-- prefixo "-- ":
-- ROLLBACK-BEGIN
-- begin;
-- set local role postgres;
-- set local lock_timeout = '15s';
-- do $for226_rb3$
-- declare
--   r record;
--   a record;
--   v_fn regprocedure;
-- begin
--   if to_regclass('for221_backup.for226_funcoes') is null then
--     raise exception 'FOR-226 rollback: for221_backup.for226_funcoes não existe; nada a restaurar';
--   end if;
--   drop function if exists public.buscar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,integer,integer,text,integer,boolean,date,date,boolean,text,text,date,date,text,text,uuid);
--   drop function if exists public.contar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,text,integer,boolean,date,date,boolean,text,text,date,date,text,text,uuid);
--   for r in select * from for221_backup.for226_funcoes
--             where nome in ('buscar_processos_incidente', 'contar_processos_incidente',
--                            'partes_passivas_mais_comuns', 'partes_passivas_buscar')
--   loop
--     execute r.def;
--     v_fn := to_regprocedure(r.assinatura);
--     execute format('revoke all on function %s from public, anon, authenticated, service_role', v_fn);
--     if r.acl is null then
--       execute format('grant execute on function %s to public', v_fn);   -- ACL default (PUBLIC + dono)
--     end if;
--     for a in select distinct x.grantee from aclexplode(r.acl) x
--               where x.privilege_type = 'EXECUTE' and x.grantee <> 'postgres'::regrole
--     loop
--       execute format('grant execute on function %s to %s', v_fn,
--                      case when a.grantee = 0 then 'public' else quote_ident(a.grantee::regrole::text) end);
--     end loop;
--   end loop;
--   update for221_backup.classificacao set classe = 'admin' where classe = 'admin_ou_parceiro';
--   delete from for221_backup.classificacao where nome in ('assert_admin_or_parceiro', '_carteira_incidente_ids');
--   alter table for221_backup.classificacao drop constraint if exists classificacao_classe_check;
--   alter table for221_backup.classificacao add constraint classificacao_classe_check
--     check (classe in ('admin', 'worker', 'fechada', 'helper'));
--   drop function if exists public._carteira_incidente_ids(uuid);
--   drop function if exists public.assert_admin_or_parceiro();
--   raise notice 'FOR-226 rollback SQL 3: ok';
-- end
-- $for226_rb3$;
-- notify pgrst, 'reload schema';   -- PostgREST relê as assinaturas (dispara no commit)
-- commit;
-- ROLLBACK-END
-- =====================================================================================================

begin;
set local role postgres;   -- objetos novos com dono postgres (mesmo padrão da FOR-221/FOR-222)
set local lock_timeout = '15s';
set local statement_timeout = '120s';

-- ---------------------------------------------------------------------------------------------------
-- 1. Pré-requisitos e drift
-- ---------------------------------------------------------------------------------------------------
do $for226_pre$
declare
  r      record;
  v_fn   regprocedure;
begin
  if to_regprocedure('public.is_admin_or_parceiro()') is null or to_regclass('public.carteira_itens') is null
     or to_regprocedure('public._carteira_acesso(uuid)') is null then
    raise exception 'FOR-226: FOR-222 não aplicada (faltam is_admin_or_parceiro(), carteira_itens ou _carteira_acesso). Aplique sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql e sql/2026-11-28_for220_2_carteiras_rpcs.sql antes deste arquivo.'
      using errcode = 'P0001';
  end if;
  if to_regprocedure('public.is_internal_call()') is null or to_regprocedure('public.is_admin()') is null
     or to_regclass('for221_backup.classificacao') is null then
    raise exception 'FOR-226: FOR-221 não aplicada (faltam is_internal_call(), is_admin() ou for221_backup.classificacao).'
      using errcode = 'P0001';
  end if;

  -- drift: o corpo tem de ser o capturado em 2026-11-28 (md5_vivo) ou o desta versão (md5_novo, reaplicação).
  -- Qualquer outro texto (alteração por outro caminho, mesmo mantendo os comentários) aborta sem sobrescrever.
  for r in select * from (values
      ('public.buscar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,integer,integer,text,integer,boolean,date,date,boolean,text,text,date,date,text,text)',
       'public.buscar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,integer,integer,text,integer,boolean,date,date,boolean,text,text,date,date,text,text,uuid)',
       '55db9c7bf4204a3dc8d9f9f86350cd4e', '9f9226be09b26c18616cf0e2c5204333'),
      ('public.contar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,text,integer,boolean,date,date,boolean,text,text,date,date,text,text)',
       'public.contar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,text,integer,boolean,date,date,boolean,text,text,date,date,text,text,uuid)',
       '4696903ca6b06563d22dd8a0898cf255', 'aea41f019bf7cd1e87a8fbebd9764676'),
      ('public.partes_passivas_mais_comuns(integer)', 'public.partes_passivas_mais_comuns(integer)',
       '47390431892e9de233058cc2366a395c', 'f61b173d9affad7f969d0a0f704693f3'),
      ('public.partes_passivas_buscar(text,integer)', 'public.partes_passivas_buscar(text,integer)',
       'dddff073cb3d69c5f38386396724d6ad', 'b7f470bd82d6f202e174cd217f769a55')
    ) as t(antiga, nova, md5_vivo, md5_novo)
  loop
    v_fn := coalesce(to_regprocedure(r.antiga), to_regprocedure(r.nova));
    if v_fn is null then
      raise exception 'FOR-226: % não existe (nem a versão nova). Drift; nada foi alterado.', r.antiga
        using errcode = 'P0001';
    end if;
    if (select md5(prosrc) from pg_proc where oid = v_fn) not in (r.md5_vivo, r.md5_novo) then
      raise exception 'FOR-226: % mudou desde 2026-11-28 (md5 do corpo diferente do vivo e desta versão). Reveja antes de aplicar; nada foi alterado.', v_fn
        using errcode = 'P0001';
    end if;
  end loop;
end
$for226_pre$;

-- ---------------------------------------------------------------------------------------------------
-- 2. Backup (schema for221_backup: sem acesso para anon/authenticated; só a 1ª execução grava)
-- ---------------------------------------------------------------------------------------------------
create table if not exists for221_backup.for226_funcoes (
  assinatura text primary key,      -- schema-qualificada, ex.: public.merge_legado_processo(uuid,uuid)
  nome       text not null,
  def        text not null,          -- pg_get_functiondef ANTES da FOR-226
  prosrc     text not null,
  acl        aclitem[],
  backup_em  timestamptz not null default now()
);
revoke all on table for221_backup.for226_funcoes from public, anon, authenticated;

insert into for221_backup.for226_funcoes (assinatura, nome, def, prosrc, acl)
select 'public.' || p.proname || '(' || coalesce((select string_agg(format_type(t, null), ',' order by o)
                                                  from unnest(p.proargtypes::oid[]) with ordinality u(t, o)), '') || ')',
       p.proname, pg_get_functiondef(p.oid), p.prosrc, p.proacl
  from pg_proc p
 where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
   and p.proname in ('buscar_processos_incidente', 'contar_processos_incidente',
                     'partes_passivas_mais_comuns', 'partes_passivas_buscar')
   and position('FOR-226' in p.prosrc) = 0
on conflict (assinatura) do nothing;

-- ---------------------------------------------------------------------------------------------------
-- 3. Helpers
-- ---------------------------------------------------------------------------------------------------
create or replace function public.assert_admin_or_parceiro()
returns void
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not (coalesce(public.is_admin_or_parceiro(), false) or public.is_internal_call()) then
    raise exception 'forbidden' using errcode = '42501', hint = 'FOR-226: requer app_metadata.role = admin ou parceiro';
  end if;
end;
$$;

-- Incidentes de uma carteira: itens avulsos ∪ todos os incidentes dos processos inteiros (resolvidos agora).
-- UNION dentro da subquery (nunca OR entre dois IN); devolve '{}' para carteira vazia.
create or replace function public._carteira_incidente_ids(p_carteira_id uuid)
returns uuid[]
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(array_agg(x.id order by x.id), '{}'::uuid[])
    from (
      select ci.incidente_id as id
        from public.carteira_itens ci
       where ci.carteira_id = p_carteira_id and ci.tipo = 'incidente'
      union
      select i.id
        from public.carteira_itens ci
        join public.incidentes i on i.processo_id = ci.processo_id
       where ci.carteira_id = p_carteira_id and ci.tipo = 'processo'
    ) x
$$;

revoke all on function public.assert_admin_or_parceiro(), public._carteira_incidente_ids(uuid)
  from public, anon, authenticated;
grant execute on function public.assert_admin_or_parceiro(), public._carteira_incidente_ids(uuid) to service_role;

-- ---------------------------------------------------------------------------------------------------
-- 4. Grid: assinatura nova (drop da antiga + create)
-- ---------------------------------------------------------------------------------------------------
drop function if exists public.buscar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,integer,integer,text,integer,boolean,date,date,boolean,text,text,date,date,text,text);
drop function if exists public.contar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,text,integer,boolean,date,date,boolean,text,text,date,date,text,text);

CREATE OR REPLACE FUNCTION public.buscar_processos_incidente(p_q text DEFAULT NULL::text, p_esfera text DEFAULT NULL::text, p_tipo text DEFAULT NULL::text, p_fase text DEFAULT NULL::text, p_macrofase text DEFAULT NULL::text, p_advogado text DEFAULT NULL::text, p_oab text DEFAULT NULL::text, p_valor_min bigint DEFAULT NULL::bigint, p_valor_max bigint DEFAULT NULL::bigint, p_elegivel boolean DEFAULT NULL::boolean, p_status text DEFAULT NULL::text, p_fase_desde_de date DEFAULT NULL::date, p_fase_desde_ate date DEFAULT NULL::date, p_limit integer DEFAULT 50, p_offset integer DEFAULT 0, p_ente_devedor text DEFAULT NULL::text, p_ano_oc integer DEFAULT NULL::integer, p_em_cumprimento boolean DEFAULT NULL::boolean, p_crawler_data_de date DEFAULT NULL::date, p_crawler_data_ate date DEFAULT NULL::date, p_crawleado boolean DEFAULT NULL::boolean, p_cessao_credito text DEFAULT NULL::text, p_acordo_homologado text DEFAULT NULL::text, p_oficio_de date DEFAULT NULL::date, p_oficio_ate date DEFAULT NULL::date, p_oficio_rejeitado text DEFAULT NULL::text, p_segredo_justica text DEFAULT NULL::text, p_carteira_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(incidente_id uuid, cumprimento_cnj text, numero_incidente text, numero_depre text, parte_ativa text, parte_passiva text, valor_acao bigint, fase text, fase_desde date, status text, tipo_previsto text, macrofase text, elegivel boolean, possivelmente_pago boolean, ordem_cronologica boolean, tramitacao_prioritaria boolean, ano_oc integer, saldo_depre bigint, valor_pago bigint, titular_nome text, titular_documento text, data_base date, data_ultimo_andamento date, crawler_status text, last_crawled_at timestamp with time zone, cessao_credito boolean, acordo_homologado boolean, has_more boolean, processo_cnj text, adv_autor_nome text, adv_autor_oab text, qtd_partes_ativas integer, data_oficio_expedido date, oficio_rejeitado boolean, data_oficio_rejeitado date, data_oficio_deferido date)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_where text;
  v_limit integer := greatest(coalesce(p_limit, 50), 1);
  v_offset integer := greatest(coalesce(p_offset, 0), 0);
  v_sql text;
  v_ord text := 'b.valor_acao';   -- expressão de ordenação da página (ver bloco 'janela recente' abaixo)
  v_ids uuid[];   -- FOR-226: incidentes da carteira (p_carteira_id)
begin
  perform public.assert_admin_or_parceiro(); /* FOR-226 guard */
  v_where := public._where_processo_incidente(
    p_esfera, p_tipo, p_fase, p_macrofase, p_status,
    p_valor_min, p_valor_max, p_elegivel,
    p_fase_desde_de, p_fase_desde_ate, p_ano_oc,
    p_ente_devedor, p_em_cumprimento,
    p_q, p_advogado, p_oab,
    p_crawler_data_de, p_crawler_data_ate, p_crawleado,
    p_cessao_credito, p_acordo_homologado);

  -- "Ofício expedido em": período inclusivo; linhas sem data (ofício não expedido) ficam de fora.
  if p_oficio_de is not null then
    v_where := v_where || format(' and i.data_oficio_expedido >= %L::date', p_oficio_de);
  end if;
  if p_oficio_ate is not null then
    v_where := v_where || format(' and i.data_oficio_expedido <= %L::date', p_oficio_ate);
  end if;
  -- "Ofício rejeitado": sim / nao / nao_verificado (NULL = incidente sem andamentos lidos).
  if p_oficio_rejeitado = 'sim' then
    v_where := v_where || ' and i.oficio_rejeitado is true';
  elsif p_oficio_rejeitado = 'nao' then
    v_where := v_where || ' and i.oficio_rejeitado is false';
  elsif p_oficio_rejeitado = 'nao_verificado' then
    v_where := v_where || ' and i.oficio_rejeitado is null';
  end if;
  -- "Segredo de justiça": o e-SAJ exigiu senha em algum job do nº DEPRE (.0500) do incidente. Mesmo critério que
  -- enfileira_sem_titular_tick usa pra nunca mais re-enfileirar. NULL = sem filtro; valor fora do enum = no-op.
  if p_segredo_justica = 'sim' then
    v_where := v_where || $s$ and i.segredo_justica$s$;
  elsif p_segredo_justica = 'nao' then
    v_where := v_where || $s$ and i.segredo_justica is not true$s$;
  end if;

  -- FOR-226: grid restrita a uma carteira (avulsos + todos os incidentes dos processos inteiros, resolvidos agora,
  -- então incidente criado depois de adicionar o processo também entra). Só dono ou admin. Com p_carteira_id nulo
  -- nada aqui roda e o SQL gerado é o mesmo de antes.
  if p_carteira_id is not null then
    perform public._carteira_acesso(p_carteira_id);   -- dono ou admin; senão 'forbidden' (42501)
    v_ids := public._carteira_incidente_ids(p_carteira_id);
    v_where := v_where || format(' and i.id = any(%L::uuid[])', v_ids);
    -- ordena as poucas linhas da carteira em vez de percorrer o índice de valor filtrando por id (mesma ordem)
    v_ord := '(b.valor_acao + 0)';
  end if;

  -- Janela recente de "Ofício expedido em": o planner assume que as linhas desse período estão espalhadas pelo
  -- índice de valor (valor_acao DESC) e o percorre descartando centenas de milhares de linhas (nov/2026: 231 mil
  -- descartadas pra achar 51; a frio 6-8 s, no limite do statement timeout). Na prática os incidentes recentes
  -- quase não têm valor e ficam no FIM desse índice. `valor_acao + 0` dá a MESMA ordem, mas desliga o uso do índice
  -- de valor pra ordenar, e o banco passa a filtrar por idx_incidentes_data_oficio_expedido e ordenar as poucas
  -- linhas (medido com EXPLAIN em 23/11: 485 ms / 169 mil páginas -> 12 ms / 1,2 mil páginas).
  -- Só vale pra janela de até 365 dias; períodos mais largos continuam no plano original (ainda sem medição).
  -- Medido em 23/11: ofício >= 2026-01-01 (82 mil linhas) -> 770 ms com valor_acao+0 (Bitmap Index Scan no índice de data),
  -- contra statement timeout (8,3 s) no plano original.
  if (p_oficio_de is not null and p_oficio_ate is null and p_oficio_de >= current_date - 365)
     or (p_oficio_de is not null and p_oficio_ate is not null and p_oficio_ate - p_oficio_de <= 365) then
    v_ord := '(b.valor_acao + 0)';
  end if;

  v_sql := format($sql$
    with base as (
      select i.id as incidente_id,
             coalesce(c.cnj, p.cnj) as cumprimento_cnj,
             p.cnj as processo_cnj,
             i.numero_incidente, i.numero_depre,
             coalesce(i.valor_depre, i.valor_acao) as valor_acao,
             i.fase, i.fase_desde, i.status,
             i.tipo_previsto, i.macrofase, i.elegivel, i.possivelmente_pago,
             i.ordem_cronologica, i.tramitacao_prioritaria, i.ano_oc, i.data_base,
             i.cessao_credito, i.qtd_partes_ativas,
             i.data_oficio_expedido, i.oficio_rejeitado, i.data_oficio_rejeitado, i.data_oficio_deferido,
             p.ente_nome as parte_passiva,
             p.last_crawled_at
        from incidentes i
        join processos p on p.id = i.processo_id
        left join cumprimentos c on c.id = i.cumprimento_id
       where %s
    ),
    page as (
      select b.* from base b
       order by %s desc nulls last
       limit %s offset %s
    ),
    paged as (
      select * from page limit %s
    )
    select pg.incidente_id, pg.cumprimento_cnj, pg.numero_incidente, pg.numero_depre,
           (select nome from partes where incidente_id=pg.incidente_id and papel='ativa' and nome is not null limit 1) as parte_ativa,
           pg.parte_passiva,
           pg.valor_acao,
           pg.fase, pg.fase_desde, pg.status,
           pg.tipo_previsto, pg.macrofase, pg.elegivel, pg.possivelmente_pago,
           pg.ordem_cronologica, pg.tramitacao_prioritaria, pg.ano_oc,
           (select max(saldo_depre) from precatorios where processo_depre = pg.numero_depre) as saldo_depre,
           (select sum(valor)::bigint from precatorios_pagamentos where processo_depre = pg.numero_depre) as valor_pago,
           (select titular_nome from djen_depre where cnj_normalizado = regexp_replace(coalesce(pg.numero_depre,''), '\D', '', 'g') limit 1) as titular_nome,
           (select titular_documento from djen_depre where cnj_normalizado = regexp_replace(coalesce(pg.numero_depre,''), '\D', '', 'g') limit 1) as titular_documento,
           pg.data_base,
           (select max(a.data) from andamentos a where a.incidente_id = pg.incidente_id) as data_ultimo_andamento,
           (select cq.status from crawler_queue cq where cq.processo_codigo = pg.processo_cnj order by cq.updated_at desc limit 1) as crawler_status,
           pg.last_crawled_at,
           pg.cessao_credito,
           (select acordo_homologado from djen_depre where cnj_normalizado = regexp_replace(coalesce(pg.numero_depre,''), '\D', '', 'g') limit 1) as acordo_homologado,
           (select count(*) from page) > %s as has_more,
           pg.processo_cnj,
           adv.nome as adv_autor_nome, adv.oab as adv_autor_oab,
           pg.qtd_partes_ativas,
           pg.data_oficio_expedido, pg.oficio_rejeitado, pg.data_oficio_rejeitado, pg.data_oficio_deferido
      from paged pg
      left join lateral (
        select string_agg(x.advogado_nome, '; ' order by x.advogado_nome) as nome,
               string_agg(coalesce(x.oab, '—'), '; ' order by x.advogado_nome) as oab
          from (select distinct pt.advogado_nome, pt.oab
                  from partes pt
                 where pt.incidente_id = pg.incidente_id and pt.papel = 'ativa'
                   and pt.advogado_nome is not null) x
      ) adv on true
     order by pg.valor_acao desc nulls last
  $sql$, v_where, v_ord, v_limit + 1, v_offset, v_limit, v_limit);

  return query execute v_sql;
end;
$function$;

CREATE OR REPLACE FUNCTION public.contar_processos_incidente(p_q text DEFAULT NULL::text, p_esfera text DEFAULT NULL::text, p_tipo text DEFAULT NULL::text, p_fase text DEFAULT NULL::text, p_macrofase text DEFAULT NULL::text, p_advogado text DEFAULT NULL::text, p_oab text DEFAULT NULL::text, p_valor_min bigint DEFAULT NULL::bigint, p_valor_max bigint DEFAULT NULL::bigint, p_elegivel boolean DEFAULT NULL::boolean, p_status text DEFAULT NULL::text, p_fase_desde_de date DEFAULT NULL::date, p_fase_desde_ate date DEFAULT NULL::date, p_ente_devedor text DEFAULT NULL::text, p_ano_oc integer DEFAULT NULL::integer, p_em_cumprimento boolean DEFAULT NULL::boolean, p_crawler_data_de date DEFAULT NULL::date, p_crawler_data_ate date DEFAULT NULL::date, p_crawleado boolean DEFAULT NULL::boolean, p_cessao_credito text DEFAULT NULL::text, p_acordo_homologado text DEFAULT NULL::text, p_oficio_de date DEFAULT NULL::date, p_oficio_ate date DEFAULT NULL::date, p_oficio_rejeitado text DEFAULT NULL::text, p_segredo_justica text DEFAULT NULL::text, p_carteira_id uuid DEFAULT NULL::uuid)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_where text;
  v_sql text;
  v_count bigint;
  v_ids uuid[];   -- FOR-226: incidentes da carteira (p_carteira_id)
begin
  perform public.assert_admin_or_parceiro(); /* FOR-226 guard */
  v_where := public._where_processo_incidente(
    p_esfera, p_tipo, p_fase, p_macrofase, p_status,
    p_valor_min, p_valor_max, p_elegivel,
    p_fase_desde_de, p_fase_desde_ate, p_ano_oc,
    p_ente_devedor, p_em_cumprimento,
    p_q, p_advogado, p_oab,
    p_crawler_data_de, p_crawler_data_ate, p_crawleado,
    p_cessao_credito, p_acordo_homologado);

  if p_oficio_de is not null then
    v_where := v_where || format(' and i.data_oficio_expedido >= %L::date', p_oficio_de);
  end if;
  if p_oficio_ate is not null then
    v_where := v_where || format(' and i.data_oficio_expedido <= %L::date', p_oficio_ate);
  end if;
  if p_oficio_rejeitado = 'sim' then
    v_where := v_where || ' and i.oficio_rejeitado is true';
  elsif p_oficio_rejeitado = 'nao' then
    v_where := v_where || ' and i.oficio_rejeitado is false';
  elsif p_oficio_rejeitado = 'nao_verificado' then
    v_where := v_where || ' and i.oficio_rejeitado is null';
  end if;
  -- "Segredo de justiça": o e-SAJ exigiu senha em algum job do nº DEPRE (.0500) do incidente. Mesmo critério que
  -- enfileira_sem_titular_tick usa pra nunca mais re-enfileirar. NULL = sem filtro; valor fora do enum = no-op.
  if p_segredo_justica = 'sim' then
    v_where := v_where || $s$ and i.segredo_justica$s$;
  elsif p_segredo_justica = 'nao' then
    v_where := v_where || $s$ and i.segredo_justica is not true$s$;
  end if;

  -- FOR-226: grid restrita a uma carteira (avulsos + todos os incidentes dos processos inteiros, resolvidos agora,
  -- então incidente criado depois de adicionar o processo também entra). Só dono ou admin. Com p_carteira_id nulo
  -- nada aqui roda e o SQL gerado é o mesmo de antes.
  if p_carteira_id is not null then
    perform public._carteira_acesso(p_carteira_id);   -- dono ou admin; senão 'forbidden' (42501)
    v_ids := public._carteira_incidente_ids(p_carteira_id);
    v_where := v_where || format(' and i.id = any(%L::uuid[])', v_ids);
  end if;

  v_sql := format(
    'select count(*) from incidentes i join processos p on p.id = i.processo_id where %s',
    v_where);

  execute v_sql into v_count;
  return v_count;
end;
$function$;

-- ---------------------------------------------------------------------------------------------------
-- 5. Combos de ente devedor: só a linha do guard muda
-- ---------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.partes_passivas_mais_comuns(p_limit integer DEFAULT 10)
 RETURNS TABLE(nome text, n_processos bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select public.assert_admin_or_parceiro(); /* FOR-226 guard */

  select mv.nome, mv.n_processos
    from public.mv_partes_passivas_mais_comuns mv
   order by mv.n_processos desc
   limit greatest(p_limit, 1);
$function$;

CREATE OR REPLACE FUNCTION public.partes_passivas_buscar(p_q text, p_limit integer DEFAULT 20)
 RETURNS TABLE(nome text, n_processos bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select public.assert_admin_or_parceiro(); /* FOR-226 guard */

  select pp.nome, count(distinct pp.processo_id) as n_processos
    from partes pp
    join processos p on p.id = pp.processo_id
   where pp.papel = 'passiva' and pp.nome is not null and p.flag_sp
     and (p_q is null or pp.nome ilike '%'||p_q||'%')
   group by pp.nome
   order by n_processos desc
   limit greatest(p_limit, 1);
$function$;

revoke all on function
  public.buscar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,integer,integer,text,integer,boolean,date,date,boolean,text,text,date,date,text,text,uuid),
  public.contar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,text,integer,boolean,date,date,boolean,text,text,date,date,text,text,uuid),
  public.partes_passivas_mais_comuns(integer),
  public.partes_passivas_buscar(text,integer)
  from public, anon;
grant execute on function
  public.buscar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,integer,integer,text,integer,boolean,date,date,boolean,text,text,date,date,text,text,uuid),
  public.contar_processos_incidente(text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,text,integer,boolean,date,date,boolean,text,text,date,date,text,text,uuid),
  public.partes_passivas_mais_comuns(integer),
  public.partes_passivas_buscar(text,integer)
  to authenticated, service_role;

-- ---------------------------------------------------------------------------------------------------
-- 6. Classificação da FOR-221 (lida pelo teste for221_2)
-- ---------------------------------------------------------------------------------------------------
alter table for221_backup.classificacao drop constraint if exists classificacao_classe_check;
alter table for221_backup.classificacao add constraint classificacao_classe_check
  check (classe in ('admin', 'worker', 'fechada', 'helper', 'admin_ou_parceiro'));

update for221_backup.classificacao
   set classe = 'admin_ou_parceiro'
 where nome in ('buscar_processos_incidente', 'contar_processos_incidente',
                'partes_passivas_mais_comuns', 'partes_passivas_buscar');

insert into for221_backup.classificacao (nome, classe, motivo) values
  ('assert_admin_or_parceiro', 'helper',  'FOR-226: só service_role'),
  ('_carteira_incidente_ids',  'fechada', 'FOR-226: interna (buscar/contar_processos_incidente)')
on conflict (nome) do update set classe = excluded.classe, motivo = excluded.motivo;

-- ---------------------------------------------------------------------------------------------------
-- 7. Auto-checagem (qualquer falha desfaz tudo)
-- ---------------------------------------------------------------------------------------------------
do $for226_check3$
declare
  v_txt text;
  v_n   integer;
begin
  select count(*) into v_n from pg_proc
   where pronamespace = 'public'::regnamespace and proname in ('buscar_processos_incidente', 'contar_processos_incidente');
  if v_n <> 2 then raise exception 'FOR-226 check: esperado 1 overload de buscar e 1 de contar, há %', v_n; end if;

  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.proname in ('buscar_processos_incidente', 'contar_processos_incidente',
                       'partes_passivas_mais_comuns', 'partes_passivas_buscar')
     and (position('public.assert_admin_or_parceiro(); /* FOR-226 guard */' in p.prosrc) = 0
          or position('assert_admin()' in p.prosrc) > 0
          or has_function_privilege('anon', p.oid, 'execute')
          or not has_function_privilege('authenticated', p.oid, 'execute')
          or not has_function_privilege('service_role', p.oid, 'execute'));
  if v_txt is not null then raise exception 'FOR-226 check: guard/EXECUTE errado em: %', v_txt; end if;

  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.proname in ('assert_admin_or_parceiro', '_carteira_incidente_ids')
     and (has_function_privilege('anon', p.oid, 'execute')
          or has_function_privilege('authenticated', p.oid, 'execute')
          or not has_function_privilege('service_role', p.oid, 'execute'));
  if v_txt is not null then raise exception 'FOR-226 check: helper executável por anon/authenticated: %', v_txt; end if;

  -- só as 4 desta migration: a FOR-233 soma carteira_obter/carteira_marcas_de à classe (reaplicação segue ok)
  if (select count(*) from for221_backup.classificacao
       where classe = 'admin_ou_parceiro'
         and nome in ('buscar_processos_incidente', 'contar_processos_incidente',
                      'partes_passivas_mais_comuns', 'partes_passivas_buscar')) <> 4 then
    raise exception 'FOR-226 check: classificação admin_ou_parceiro não tem as 4 funções';
  end if;

  raise notice 'FOR-226 SQL 3: ok';
end
$for226_check3$;

-- A assinatura de buscar/contar mudou: o PostgREST precisa reler o schema (o NOTIFY só dispara no commit).
notify pgrst, 'reload schema';

commit;
