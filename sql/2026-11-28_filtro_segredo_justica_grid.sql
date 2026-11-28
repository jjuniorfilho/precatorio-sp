-- Filtro "Segredo de justiça" (Sim/Não) na grade Processo x Incidente.
--
-- Novo parâmetro p_segredo_justica ('sim' | 'nao' | NULL) em buscar_processos_incidente e contar_processos_incidente.
-- 'sim' = existe job em crawler_queue com status 'segredo_justica' para o CNJ do processo (o e-SAJ exigiu senha).
-- Base: versões VIVAS confirmadas em 28/11/2026 (usa valor_depre = etapa 4 de 2026-11-23_valor_depre_etapa4_rpcs.sql,
-- e a janela recente de ofício). NADA além do novo filtro foi alterado nelas. _where_processo_incidente não muda.
--
-- Como o parâmetro muda a assinatura, as versões antigas são removidas (senão ficariam sobrecargas duplicadas).
-- APLICAR ESTE SQL ANTES de publicar o frontend (o front passa a enviar p_segredo_justica).
--
-- Desempenho: 'sim' é seletivo (exists em crawler_queue por processo_codigo). 'nao' sem outros filtros é anti-join sobre
-- a base inteira e pode ser lento: use junto com outro filtro. Conferir depois de aplicar:
--   explain (analyze, buffers) select i.id from incidentes i join processos p on p.id = i.processo_id
--    where p.flag_sp and exists (select 1 from crawler_queue sj where sj.processo_codigo = p.cnj and sj.status = 'segredo_justica')
--    order by coalesce(i.valor_depre, i.valor_acao) desc nulls last limit 51;
--
-- ROLLBACK: reaplicar buscar_processos_incidente de 2026-11-23_valor_depre_etapa4_rpcs.sql e contar_processos_incidente
-- de 2026-11-12_oficio_expedido_rejeitado.sql, e dropar as versões novas (com p_segredo_justica).

begin;

drop function if exists public.buscar_processos_incidente(
  text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,
  integer,integer,text,integer,boolean,date,date,boolean,text,text,date,date,text);
drop function if exists public.contar_processos_incidente(
  text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,
  text,integer,boolean,date,date,boolean,text,text,date,date,text);

create or replace function public.buscar_processos_incidente(
  p_q text default null, p_esfera text default null, p_tipo text default null,
  p_fase text default null, p_macrofase text default null, p_advogado text default null,
  p_oab text default null, p_valor_min bigint default null, p_valor_max bigint default null,
  p_elegivel boolean default null, p_status text default null,
  p_fase_desde_de date default null, p_fase_desde_ate date default null,
  p_limit integer default 50, p_offset integer default 0,
  p_ente_devedor text default null, p_ano_oc integer default null,
  p_em_cumprimento boolean default null,
  p_crawler_data_de date default null, p_crawler_data_ate date default null,
  p_crawleado boolean default null,
  p_cessao_credito text default null,
  p_acordo_homologado text default null,
  p_oficio_de date default null, p_oficio_ate date default null,
  p_oficio_rejeitado text default null,
  p_segredo_justica text default null)
returns table(
  incidente_id uuid, cumprimento_cnj text, numero_incidente text, numero_depre text,
  parte_ativa text, parte_passiva text, valor_acao bigint,
  fase text, fase_desde date, status text,
  tipo_previsto text, macrofase text, elegivel boolean, possivelmente_pago boolean,
  ordem_cronologica boolean, tramitacao_prioritaria boolean, ano_oc integer,
  saldo_depre bigint, valor_pago bigint,
  titular_nome text, titular_documento text,
  data_base date, data_ultimo_andamento date,
  crawler_status text, last_crawled_at timestamptz,
  cessao_credito boolean, acordo_homologado boolean,
  has_more boolean, processo_cnj text,
  adv_autor_nome text, adv_autor_oab text,
  qtd_partes_ativas integer,
  data_oficio_expedido date, oficio_rejeitado boolean,
  data_oficio_rejeitado date, data_oficio_deferido date)
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_where text;
  v_limit integer := greatest(coalesce(p_limit, 50), 1);
  v_offset integer := greatest(coalesce(p_offset, 0), 0);
  v_sql text;
  v_ord text := 'b.valor_acao';   -- expressão de ordenação da página (ver bloco 'janela recente' abaixo)
begin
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
  -- "Segredo de justiça": o e-SAJ exigiu senha em algum job deste CNJ (crawler_queue.status). Mesmo critério que
  -- enfileira_sem_titular_tick usa pra nunca mais re-enfileirar. NULL = sem filtro; valor fora do enum = no-op.
  if p_segredo_justica = 'sim' then
    v_where := v_where || $s$ and exists (select 1 from crawler_queue sj where sj.processo_codigo = p.cnj and sj.status = 'segredo_justica')$s$;
  elsif p_segredo_justica = 'nao' then
    v_where := v_where || $s$ and not exists (select 1 from crawler_queue sj where sj.processo_codigo = p.cnj and sj.status = 'segredo_justica')$s$;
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

create or replace function public.contar_processos_incidente(
  p_q text default null, p_esfera text default null, p_tipo text default null,
  p_fase text default null, p_macrofase text default null, p_advogado text default null,
  p_oab text default null, p_valor_min bigint default null, p_valor_max bigint default null,
  p_elegivel boolean default null, p_status text default null,
  p_fase_desde_de date default null, p_fase_desde_ate date default null,
  p_ente_devedor text default null, p_ano_oc integer default null,
  p_em_cumprimento boolean default null,
  p_crawler_data_de date default null, p_crawler_data_ate date default null,
  p_crawleado boolean default null,
  p_cessao_credito text default null,
  p_acordo_homologado text default null,
  p_oficio_de date default null, p_oficio_ate date default null,
  p_oficio_rejeitado text default null,
  p_segredo_justica text default null)
returns bigint
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_where text;
  v_sql text;
  v_count bigint;
begin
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
  -- "Segredo de justiça": o e-SAJ exigiu senha em algum job deste CNJ (crawler_queue.status). Mesmo critério que
  -- enfileira_sem_titular_tick usa pra nunca mais re-enfileirar. NULL = sem filtro; valor fora do enum = no-op.
  if p_segredo_justica = 'sim' then
    v_where := v_where || $s$ and exists (select 1 from crawler_queue sj where sj.processo_codigo = p.cnj and sj.status = 'segredo_justica')$s$;
  elsif p_segredo_justica = 'nao' then
    v_where := v_where || $s$ and not exists (select 1 from crawler_queue sj where sj.processo_codigo = p.cnj and sj.status = 'segredo_justica')$s$;
  end if;

  v_sql := format(
    'select count(*) from incidentes i join processos p on p.id = i.processo_id where %s',
    v_where);

  execute v_sql into v_count;
  return v_count;
end;
$function$;

grant execute on function public.buscar_processos_incidente(
  text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,
  integer,integer,text,integer,boolean,date,date,boolean,text,text,date,date,text,text
) to anon, authenticated;

grant execute on function public.contar_processos_incidente(
  text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,
  text,integer,boolean,date,date,boolean,text,text,date,date,text,text
) to anon, authenticated;

commit;

notify pgrst, 'reload schema';
