-- Multi-worker (plano-crawler-multi-vps.md, Fase 0.1 + 0.2): claim_crawler_jobs passa a aceitar
--   p_tipo      'depre' (requisitórios .0500) | 'comum' (todo o resto) | NULL (qualquer — comportamento atual)
--   p_worker_id texto livre que identifica o worker; gravado em crawler_queue.claimed_by
-- e crawler_queue ganha a coluna `claimed_by`.
--
-- COMPATÍVEL COM O WORKER ATUAL: os dois parâmetros novos têm DEFAULT NULL, então a chamada antiga
-- claim_crawler_jobs({p_limit}) continua resolvendo e se comporta exatamente como hoje (mesma
-- ordenação: backfill por último, depois scheduled_at — ver 2026-08-16_for143_claim_prioriza_nao_backfill.sql).
-- Por isso este SQL pode ser aplicado ANTES do deploy do worker novo, sem derrubar o crawler que
-- está rodando.
--
-- Atenção: DROP + CREATE (muda a assinatura). Se as duas versões coexistissem, o PostgREST ficaria
-- ambíguo ao receber só p_limit. O DROP reseta os GRANTs: refeitos abaixo (authenticated + service_role,
-- sem anon; o worker autentica como admin via login, "Opção B").
--
-- Índice novo: o filtro por tipo usa a regex do sufixo .0500 (mesma de isDepre() no worker). Sem um
-- índice casando essa expressão, o claim por tipo varreria os jobs do outro tipo. É um índice PARCIAL
-- (só status='pendente'), pequeno. CREATE INDEX comum (não CONCURRENTLY — o SQL Editor roda em
-- transação) bloqueia escritas em crawler_queue enquanto constrói: aplicar fora do pico e, se o
-- SQL Editor der statement timeout, rodar o CREATE INDEX isolado por psql.
--
-- Re-executável. Aplicar no SQL Editor do banco do worker-crawler.

-- 1) Rastreio: quem pegou o job (nulo = job antigo ou worker sem WORKER_ID). Coluna nula sem default:
--    instantânea no Postgres (não reescreve a tabela).
ALTER TABLE public.crawler_queue ADD COLUMN IF NOT EXISTS claimed_by text;

-- 2) Índice de apoio ao claim por tipo (parcial, só pendentes).
CREATE INDEX IF NOT EXISTS idx_crawler_queue_claim_tipo
  ON public.crawler_queue ((processo_codigo ~ '\.8\.26\.0500$'), (origem = 'backfill'), scheduled_at)
  WHERE status = 'pendente';

-- 3) claim com tipo e worker_id.
DROP FUNCTION IF EXISTS public.claim_crawler_jobs(int);

CREATE FUNCTION public.claim_crawler_jobs(
  p_limit int, p_tipo text DEFAULT NULL, p_worker_id text DEFAULT NULL
) RETURNS SETOF crawler_queue
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF p_tipo IS NOT NULL AND p_tipo NOT IN ('depre', 'comum') THEN
    RAISE EXCEPTION 'claim_crawler_jobs: p_tipo inválido (%): use depre, comum ou NULL', p_tipo;
  END IF;

  -- Três ramos (em vez de um OR/CASE no WHERE) pra o planner conseguir usar os índices parciais:
  -- sem tipo → idx_crawler_queue_claim_prioridade; com tipo → idx_crawler_queue_claim_tipo.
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
          ORDER BY (origem = 'backfill'), scheduled_at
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

REVOKE ALL ON FUNCTION public.claim_crawler_jobs(int, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.claim_crawler_jobs(int, text, text) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';

-- ---------------------------------------------------------------------------------------------
-- VERIFICAÇÃO (rodar manualmente após aplicar; limpar os jobs de teste em seguida):
--   insert into crawler_queue (processo_codigo, origem, status) values
--     ('0000001-00.2020.8.26.0500', 'manual', 'pendente'),
--     ('0000002-00.2020.8.26.0053', 'manual', 'pendente');
--   select processo_codigo, claimed_by from claim_crawler_jobs(1, 'depre', 'teste');   -- esperado: o .0500
--   select processo_codigo, claimed_by from claim_crawler_jobs(1, 'comum', 'teste');   -- esperado: o .0053
--   select * from claim_crawler_jobs(1);                                               -- compat: sem parâmetros novos
--   update crawler_queue set status = 'ok' where processo_codigo in ('0000001-00.2020.8.26.0500','0000002-00.2020.8.26.0053');
--   delete from crawler_queue where processo_codigo in ('0000001-00.2020.8.26.0500','0000002-00.2020.8.26.0053');
--   -- plano de execução (esperado: Index Scan em idx_crawler_queue_claim_tipo, sem Seq Scan + Sort):
--   explain select id from crawler_queue where status = 'pendente' and scheduled_at <= now()
--      and (processo_codigo ~ '\.8\.26\.0500$') order by (origem = 'backfill'), scheduled_at limit 25;
--
-- ROLLBACK (volta ao comportamento original):
--   drop function public.claim_crawler_jobs(int, text, text);
--   -- recriar a versão de sql/2026-08-16_for143_claim_prioriza_nao_backfill.sql
--   drop index if exists idx_crawler_queue_claim_tipo;  alter table crawler_queue drop column if exists claimed_by;
-- ---------------------------------------------------------------------------------------------
