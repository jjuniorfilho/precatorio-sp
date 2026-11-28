-- claim_crawler_jobs: novo p_tipo = 'backfill' (só origem 'backfill', só cpopg) para um worker dedicado ao
-- estoque antigo (ex.: servidor Windows temporário), sem disputar dje_diario/manual/refresh com as VPS.
--
-- Os ramos NULL, 'depre' (com a ordem por expedição mais recente de 22/11) e 'comum' ficam IDÊNTICOS ao
-- que está em produção (sql/2026-11-22_claim_depre_mais_recentes_primeiro.sql); só a validação de p_tipo
-- aceita 'backfill' e entra o ramo novo. Mesma assinatura (int, text, text): CREATE OR REPLACE, GRANTs ficam,
-- workers atuais não mudam de comportamento. Pré-requisito do worker com JOB_TIPO=backfill.
--
-- Rollback: reaplicar sql/2026-11-22_claim_depre_mais_recentes_primeiro.sql.

CREATE OR REPLACE FUNCTION public.claim_crawler_jobs(
  p_limit int, p_tipo text DEFAULT NULL, p_worker_id text DEFAULT NULL
) RETURNS SETOF crawler_queue
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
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
END; $$;

NOTIFY pgrst, 'reload schema';

-- VERIFICAÇÃO (só leitura; não pega job): quantos o worker backfill enxerga e a fila que ele NÃO pega.
--   select count(*) filter (where origem='backfill' and processo_codigo !~ '\.8\.26\.0500$') as para_o_windows,
--          count(*) filter (where origem<>'backfill') as para_as_vps
--     from crawler_queue where status='pendente' and scheduled_at <= now();
