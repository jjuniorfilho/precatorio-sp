-- FOR-221 — definições VIVAS (pg_get_functiondef, produção, 2026-11-28) do subconjunto carregado no sandbox.
-- Fixture de teste: NÃO aplicar em produção. Usado por sql/sandbox/for221_validate_local.sh.

CREATE OR REPLACE FUNCTION public.claim_crawler_jobs(p_limit integer, p_tipo text DEFAULT NULL::text, p_worker_id text DEFAULT NULL::text)
 RETURNS SETOF crawler_queue
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF p_tipo IS NOT NULL AND p_tipo NOT IN ('depre', 'comum', 'backfill') THEN
    RAISE EXCEPTION 'claim_crawler_jobs: p_tipo inválido (%): use depre, comum, backfill ou NULL', p_tipo;
  END IF;

  IF p_tipo IS NULL THEN
    RETURN QUERY
    WITH u AS (
      UPDATE crawler_queue q
         SET status = 'processando', claimed_at = now(), updated_at = now(), claimed_by = p_worker_id
       WHERE q.id IN (
         SELECT id FROM crawler_queue
          WHERE status = 'pendente' AND scheduled_at <= now()
          ORDER BY CASE WHEN origem = 'backfill' THEN 1 ELSE 0 END, scheduled_at
          FOR UPDATE SKIP LOCKED
          LIMIT p_limit)
      RETURNING q.*)
    SELECT * FROM u;
  ELSIF p_tipo = 'depre' THEN
    RETURN QUERY
    WITH u AS (
      UPDATE crawler_queue q
         SET status = 'processando', claimed_at = now(), updated_at = now(), claimed_by = p_worker_id
       WHERE q.id IN (
         SELECT id FROM crawler_queue
          WHERE status = 'pendente' AND scheduled_at <= now()
            AND (processo_codigo ~ '\.8\.26\.0500$')
          ORDER BY (origem = 'backfill'),
                   (SELECT max(i.data_oficio_expedido) FROM incidentes i
                     WHERE i.numero_depre = crawler_queue.processo_codigo) DESC NULLS LAST,  -- expedição mais recente
                   scheduled_at
          FOR UPDATE SKIP LOCKED
          LIMIT p_limit)
      RETURNING q.*)
    SELECT * FROM u;
  ELSIF p_tipo = 'backfill' THEN
    -- Worker dedicado ao estoque antigo (ex.: servidor Windows temporário): SÓ origem 'backfill' e SÓ cpopg
    -- (os .0500 de backfill continuam com o worker depre). Não disputa dje_diario/manual/refresh com as VPS.
    RETURN QUERY
    WITH u AS (
      UPDATE crawler_queue q
         SET status = 'processando', claimed_at = now(), updated_at = now(), claimed_by = p_worker_id
       WHERE q.id IN (
         SELECT id FROM crawler_queue
          WHERE status = 'pendente' AND scheduled_at <= now()
            AND origem = 'backfill'
            AND NOT (processo_codigo ~ '\.8\.26\.0500$')
          ORDER BY scheduled_at
          FOR UPDATE SKIP LOCKED
          LIMIT p_limit)
      RETURNING q.*)
    SELECT * FROM u;
  ELSE -- 'comum'
    RETURN QUERY
    WITH u AS (
      UPDATE crawler_queue q
         SET status = 'processando', claimed_at = now(), updated_at = now(), claimed_by = p_worker_id
       WHERE q.id IN (
         SELECT id FROM crawler_queue
          WHERE status = 'pendente' AND scheduled_at <= now()
            AND NOT (processo_codigo ~ '\.8\.26\.0500$')
          ORDER BY (origem = 'backfill'), scheduled_at
          FOR UPDATE SKIP LOCKED
          LIMIT p_limit)
      RETURNING q.*)
    SELECT * FROM u;
  END IF;
END; $function$
;

CREATE OR REPLACE FUNCTION public.coleta_config_listar()
 RETURNS TABLE(rotina text, enabled boolean, params jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select rotina, enabled, params from coleta_config;
$function$
;

CREATE OR REPLACE FUNCTION public.coleta_config_set_enabled(p_rotina text, p_enabled boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  update coleta_config set enabled = p_enabled where rotina = p_rotina;
  return found;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.crawler_status_quadro()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
 SET statement_timeout TO '60s'
AS $function$
  with q as (
    select status, origem, claimed_by, created_at, updated_at,
           case when processo_codigo ~ '\.8\.26\.0500$' then 'depre'
                when origem = 'backfill' then 'comum_backfill'
                when origem = 'refresh' then 'comum_refresh'
                else 'comum_prioritaria' end as fila
      from crawler_queue
     where status in ('pendente', 'processando')
        or updated_at >= now() - interval '24 hours'
        or created_at >= now() - interval '24 hours'
  ),
  final_24h as (select * from q where status in ('ok', 'erro', 'segredo_justica') and updated_at >= now() - interval '24 hours'),
  filas as (
    select f.fila,
           count(*) filter (where q.status = 'pendente') as pendentes,
           count(*) filter (where q.status = 'processando') as processando,
           count(*) filter (where q.status = 'ok' and q.updated_at >= now() - interval '24 hours') as ok_24h,
           count(*) filter (where q.status = 'erro' and q.updated_at >= now() - interval '24 hours') as erro_24h,
           count(*) filter (where q.status = 'segredo_justica' and q.updated_at >= now() - interval '24 hours') as segredo_24h,
           count(*) filter (where q.status in ('ok', 'erro', 'segredo_justica') and q.updated_at >= now() - interval '24 hours') as total_24h,
           count(*) filter (where q.status in ('ok', 'erro', 'segredo_justica') and q.updated_at >= now() - interval '3 hours') as total_3h,
           count(*) filter (where q.created_at >= now() - interval '24 hours') as entrada_24h
      from (values ('depre'), ('comum_prioritaria'), ('comum_refresh'), ('comum_backfill')) f(fila)
      left join q on q.fila = f.fila
     group by f.fila
  ),
  workers as (
    select coalesce(claimed_by, '(sem worker)') as claimed_by,
           count(*) filter (where status = 'ok') as ok_24h,
           count(*) filter (where status = 'erro') as erro_24h,
           count(*) filter (where status = 'segredo_justica') as segredo_24h,
           count(*) as total_24h,
           count(*) filter (where updated_at >= now() - interval '3 hours') as total_3h,
           max(updated_at) as ultimo_job
      from final_24h
     group by 1
  ),
  proc as (
    select coalesce(claimed_by, '(sem worker)') as claimed_by, count(*) as n
      from q where status = 'processando' group by 1
  )
  select jsonb_build_object(
    'gerado_em', now(),
    'workers', coalesce((select jsonb_agg(jsonb_build_object(
        'claimed_by', w.claimed_by, 'ok_24h', w.ok_24h, 'erro_24h', w.erro_24h, 'segredo_24h', w.segredo_24h,
        'total_24h', w.total_24h, 'total_3h', w.total_3h, 'ultimo_job', w.ultimo_job,
        'processando', coalesce(p.n, 0)) order by w.claimed_by)
      from workers w left join proc p using (claimed_by)), '[]'::jsonb),
    'filas', coalesce((select jsonb_agg(to_jsonb(f) order by f.fila) from filas f), '[]'::jsonb)
  );
$function$
;

CREATE OR REPLACE FUNCTION public.enqueue_crawler_job(p_processo_codigo text, p_origem text DEFAULT 'manual'::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF EXISTS (
    SELECT 1 FROM processos
     WHERE processo_codigo = p_processo_codigo
       AND next_crawl_at IS NOT NULL AND next_crawl_at > NOW()
  ) THEN
    RETURN;  -- ainda fresco
  END IF;
  INSERT INTO crawler_queue (processo_codigo, origem)
  VALUES (p_processo_codigo, p_origem)
  ON CONFLICT DO NOTHING;  -- unique parcial em aberto
END; $function$
;

CREATE OR REPLACE FUNCTION public.enfileirar_processos_lead(p_processo_depre text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_cnj text;
  v_n integer := 0;
BEGIN
  FOR v_cnj IN
    SELECT DISTINCT btrim(x)
    FROM regexp_split_to_table(coalesce(p_processo_depre, ''), ',') AS x
    WHERE btrim(x) <> ''
  LOOP
    CONTINUE WHEN v_cnj LIKE '%.8.26.0000';
    CONTINUE WHEN EXISTS (
      SELECT 1 FROM djen_depre d
      WHERE d.cnj_normalizado = regexp_replace(v_cnj, '\D', '', 'g')
        AND d.ficha_crawled_at IS NOT NULL
    );
    BEGIN
      PERFORM enqueue_crawler_job(v_cnj, 'manual');
      v_n := v_n + 1;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'enfileirar_processos_lead: falha ao enfileirar %: %', v_cnj, SQLERRM;
    END;
  END LOOP;
  RETURN v_n;
END;
$function$
;

CREATE OR REPLACE FUNCTION public.partes_passivas_mais_comuns(p_limit integer DEFAULT 10)
 RETURNS TABLE(nome text, n_processos bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select mv.nome, mv.n_processos
    from public.mv_partes_passivas_mais_comuns mv
   order by mv.n_processos desc
   limit greatest(p_limit, 1);
$function$
;

CREATE OR REPLACE FUNCTION public.recalcula_qtd_partes_ativas(p_ids uuid[])
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  UPDATE public.incidentes i
     SET qtd_partes_ativas = COALESCE(c.qtd, 0)
    FROM unnest(p_ids) AS x(id)
    LEFT JOIN (
      SELECT p.incidente_id,
             count(DISTINCT COALESCE(NULLIF(p.documento, ''),
                                     upper(regexp_replace(btrim(p.nome), '\s+', ' ', 'g')))) AS qtd
        FROM public.partes p
       WHERE p.papel = 'ativa'
         AND p.incidente_id = ANY (p_ids)
       GROUP BY p.incidente_id
    ) c ON c.incidente_id = x.id
   WHERE i.id = x.id
     AND i.qtd_partes_ativas IS DISTINCT FROM COALESCE(c.qtd, 0);
$function$
;

CREATE OR REPLACE FUNCTION public.refresh_mv_partes_passivas_mais_comuns()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  refresh materialized view concurrently public.mv_partes_passivas_mais_comuns;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.skip_crawler_job(p_id uuid, p_motivo text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  UPDATE crawler_queue
     SET status = 'segredo_justica', erro = p_motivo, erro_categoria = NULL, updated_at = NOW()
   WHERE id = p_id;
$function$
;

CREATE OR REPLACE FUNCTION public.trg_leads_enfileira_crawler()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.processo_depre IS NOT DISTINCT FROM OLD.processo_depre THEN
    RETURN NEW;
  END IF;
  BEGIN
    PERFORM public.enfileirar_processos_lead(NEW.processo_depre);
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'trg_leads_enfileira_crawler: %', SQLERRM;
  END;
  RETURN NEW;
END;
$function$
;

CREATE OR REPLACE FUNCTION public.trg_partes_qtd_del()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  PERFORM public.recalcula_qtd_partes_ativas(ARRAY(SELECT DISTINCT incidente_id FROM old_rows));
  RETURN NULL;
END $function$
;

CREATE OR REPLACE FUNCTION public.trg_partes_qtd_ins()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  PERFORM public.recalcula_qtd_partes_ativas(ARRAY(SELECT DISTINCT incidente_id FROM new_rows));
  RETURN NULL;
END $function$
;

CREATE OR REPLACE FUNCTION public.trg_partes_qtd_upd()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  PERFORM public.recalcula_qtd_partes_ativas(ARRAY(
    SELECT incidente_id FROM old_rows UNION SELECT incidente_id FROM new_rows));
  RETURN NULL;
END $function$
;

CREATE OR REPLACE FUNCTION public.update_updated_at()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN NEW.updated_at = NOW(); RETURN NEW; END;
$function$
;

CREATE OR REPLACE FUNCTION public._where_processo_incidente(p_esfera text, p_tipo text, p_fase text, p_macrofase text, p_status text, p_valor_min bigint, p_valor_max bigint, p_elegivel boolean, p_fase_desde_de date, p_fase_desde_ate date, p_ano_oc integer, p_ente_devedor text, p_em_cumprimento boolean, p_q text, p_advogado text, p_oab text, p_crawler_data_de date DEFAULT NULL::date, p_crawler_data_ate date DEFAULT NULL::date, p_crawleado boolean DEFAULT NULL::boolean, p_cessao_credito text DEFAULT NULL::text, p_acordo_homologado text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 STABLE
AS $function$
declare
  v_where text := 'p.flag_sp';
  v_digits text;
  v_pattern text;
  v_advogado_norm text;
  v_oab_norm text;
begin
  if p_esfera is not null then
    v_where := v_where || format(' and p.ente_esfera = %L', p_esfera);
  end if;
  if p_tipo is not null then
    v_where := v_where || format(' and i.tipo_previsto = %L', p_tipo);
  end if;
  if p_fase is not null then
    v_where := v_where || format(' and i.fase = %L', p_fase);
  end if;
  if p_macrofase is not null then
    v_where := v_where || format(' and i.macrofase = %L', p_macrofase);
  end if;
  if p_status is not null then
    v_where := v_where || format(' and i.status = %L', p_status);
  end if;
  if p_valor_min is not null then
    v_where := v_where || format(
      $sql$ and least(coalesce(i.valor_depre, i.valor_acao), (select max(pr.saldo_depre) from precatorios pr where pr.processo_depre = i.numero_depre)) >= %L::bigint$sql$,
      p_valor_min);
  end if;
  if p_valor_max is not null then
    v_where := v_where || format(
      $sql$ and least(coalesce(i.valor_depre, i.valor_acao), (select max(pr.saldo_depre) from precatorios pr where pr.processo_depre = i.numero_depre)) <= %L::bigint$sql$,
      p_valor_max);
  end if;
  if p_elegivel is not null then
    v_where := v_where || format(' and i.elegivel = %L::boolean', p_elegivel);
  end if;
  if p_fase_desde_de is not null then
    v_where := v_where || format(' and i.fase_desde >= %L::date', p_fase_desde_de);
  end if;
  if p_fase_desde_ate is not null then
    v_where := v_where || format(' and i.fase_desde <= %L::date', p_fase_desde_ate);
  end if;
  if p_ano_oc is not null then
    v_where := v_where || format(' and i.ano_oc = %L::integer', p_ano_oc);
  end if;
  if p_ente_devedor is not null then
    v_where := v_where || format(
      $sql$ and i.processo_id in (select pp.processo_id from partes pp where pp.papel = 'passiva' and pp.nome = %L)$sql$,
      p_ente_devedor);
  end if;
  if p_em_cumprimento is not null then
    v_where := v_where || format(' and i.em_cumprimento_real = %L::boolean', p_em_cumprimento);
  end if;
  if p_crawler_data_de is not null then
    v_where := v_where || format(' and p.last_crawled_at >= %L::timestamptz', p_crawler_data_de);
  end if;
  if p_crawler_data_ate is not null then
    v_where := v_where || format(' and p.last_crawled_at < %L::timestamptz', (p_crawler_data_ate + 1));
  end if;
  if p_crawleado is not null then
    if p_crawleado then
      v_where := v_where || ' and p.last_crawled_at is not null';
    else
      v_where := v_where || ' and p.last_crawled_at is null';
    end if;
  end if;
  -- FOR-202: coluna direta em incidentes, sem JOIN — nunca interpolado como literal na
  -- SQL dinâmica (resolvido em PL/pgSQL puro via IF/ELSIF, mesmo espírito defensivo do
  -- resto desta função); valor fora do enum esperado é no-op silencioso.
  if p_cessao_credito = 'sim' then
    v_where := v_where || ' and i.cessao_credito = true';
  elsif p_cessao_credito = 'nao' then
    v_where := v_where || ' and i.cessao_credito = false';
  elsif p_cessao_credito = 'nao_verificado' then
    v_where := v_where || ' and i.cessao_credito is null';
  end if;
  -- FOR-203: o filtro antigo comparava regexp_replace(i.numero_depre,...) com
  -- djen_depre.cnj_normalizado linha a linha de incidentes (sem btree na expressão) ->
  -- timeout 57014 com acordo=sim. Agora parte do lado pequeno (djen_depre, índice parcial
  -- idx_djen_depre_acordo_cnj) e entra em incidentes por idx_incidentes_numero_depre,
  -- reformatando cnj_normalizado (20 dígitos) pro formato com pontuação de numero_depre.
  if p_acordo_homologado = 'sim' then
    v_where := v_where || $sql$ and i.numero_depre in (
      select regexp_replace(d.cnj_normalizado, '^(\d{7})(\d{2})(\d{4})(\d)(\d{2})(\d{4})$', '\1-\2.\3.\4.\5.\6')
        from djen_depre d where d.acordo_homologado = true
    )$sql$;
  elsif p_acordo_homologado = 'nao' then
    v_where := v_where || $sql$ and i.numero_depre in (
      select regexp_replace(d.cnj_normalizado, '^(\d{7})(\d{2})(\d{4})(\d)(\d{2})(\d{4})$', '\1-\2.\3.\4.\5.\6')
        from djen_depre d where d.acordo_homologado = false
    )$sql$;
  elsif p_acordo_homologado = 'nao_verificado' then
    v_where := v_where || $sql$ and (
      i.numero_depre is null
      or i.numero_depre not in (
        select regexp_replace(d.cnj_normalizado, '^(\d{7})(\d{2})(\d{4})(\d)(\d{2})(\d{4})$', '\1-\2.\3.\4.\5.\6')
          from djen_depre d where d.acordo_homologado is not null
      )
    )$sql$;
  end if;
  if p_q is not null then
    v_digits := regexp_replace(p_q, '\D', '', 'g');
    v_pattern := '%' || v_digits || '%';
    -- FOR-203 (addendum): sem dígitos suficientes o padrão vira '%%' (casa com tudo) e a
    -- busca varre a base inteira -> timeout 57014 (ex.: q='abc'). Menos de 3 dígitos não
    -- identifica processo/DEPRE: devolve vazio em vez de varrer.
    if length(v_digits) < 3 then
      v_where := v_where || ' and false';
    else
    v_where := v_where || format(
      $sql$ and i.id in (
        select ii2.id
          from incidentes ii2
          join (
            select pp.id as processo_id from processos pp where pp.cnj_normalizado ilike %L
            union
            select ii.processo_id from incidentes ii
            join cumprimentos cc on cc.id = ii.cumprimento_id
             where cc.cnj_normalizado ilike %L
          ) mp on mp.processo_id = ii2.processo_id
        union
        select iii.id from incidentes iii
         where regexp_replace(coalesce(iii.numero_depre,''), '\D', '', 'g') ilike %L
      )$sql$,
      v_pattern, v_pattern, v_pattern);
    end if;
  end if;
  if p_advogado is not null then
    v_advogado_norm := '%' || btrim(regexp_replace(replace(p_advogado, chr(160), ' '), '\s+', ' ', 'g')) || '%';
    v_where := v_where || format(
      $sql$ and exists (
        select 1 from partes a where a.incidente_id = i.id and a.papel='ativa'
          and btrim(regexp_replace(replace(a.advogado_nome, chr(160), ' '), '\s+', ' ', 'g')) ilike %L
      )$sql$,
      v_advogado_norm);
  end if;
  if p_oab is not null then
    v_oab_norm := upper(regexp_replace(p_oab, '[^0-9A-Za-z]', '', 'g'));
    v_where := v_where || format(
      $sql$ and exists (
        select 1 from partes a where a.incidente_id = i.id and a.papel='ativa' and a.oab_normalizada = %L
      )$sql$,
      v_oab_norm);
  end if;

  return v_where;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.contar_processos_incidente(p_q text DEFAULT NULL::text, p_esfera text DEFAULT NULL::text, p_tipo text DEFAULT NULL::text, p_fase text DEFAULT NULL::text, p_macrofase text DEFAULT NULL::text, p_advogado text DEFAULT NULL::text, p_oab text DEFAULT NULL::text, p_valor_min bigint DEFAULT NULL::bigint, p_valor_max bigint DEFAULT NULL::bigint, p_elegivel boolean DEFAULT NULL::boolean, p_status text DEFAULT NULL::text, p_fase_desde_de date DEFAULT NULL::date, p_fase_desde_ate date DEFAULT NULL::date, p_ente_devedor text DEFAULT NULL::text, p_ano_oc integer DEFAULT NULL::integer, p_em_cumprimento boolean DEFAULT NULL::boolean, p_crawler_data_de date DEFAULT NULL::date, p_crawler_data_ate date DEFAULT NULL::date, p_crawleado boolean DEFAULT NULL::boolean, p_cessao_credito text DEFAULT NULL::text, p_acordo_homologado text DEFAULT NULL::text, p_oficio_de date DEFAULT NULL::date, p_oficio_ate date DEFAULT NULL::date, p_oficio_rejeitado text DEFAULT NULL::text, p_segredo_justica text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  -- "Segredo de justiça": o e-SAJ exigiu senha em algum job do nº DEPRE (.0500) do incidente. Mesmo critério que
  -- enfileira_sem_titular_tick usa pra nunca mais re-enfileirar. NULL = sem filtro; valor fora do enum = no-op.
  if p_segredo_justica = 'sim' then
    v_where := v_where || $s$ and i.segredo_justica$s$;
  elsif p_segredo_justica = 'nao' then
    v_where := v_where || $s$ and i.segredo_justica is not true$s$;
  end if;

  v_sql := format(
    'select count(*) from incidentes i join processos p on p.id = i.processo_id where %s',
    v_where);

  execute v_sql into v_count;
  return v_count;
end;
$function$
;
