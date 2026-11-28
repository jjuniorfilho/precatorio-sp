-- Novo status 'segredo_justica' em crawler_queue — requisitório (.0500) que o portal e-SAJ só abre
-- com senha do processo/certificado (res. 121 CNJ). O worker deixa de marcar esses jobs como 'ok'
-- (que aparecia como "Crawleado" sem dado nenhum) e de gastar tentativas/erro: o job sai da fila
-- ativa e fica rastreável neste status. Não é retentado por requeue_failed (só olha 'erro').
--
-- Aplicar no SQL Editor do banco que o worker-crawler usa, ANTES de deployar o worker novo
-- (que chama skip_crawler_job — se a função não existir, o PostgREST não a resolve e o skip falha).
-- Re-executável.

-- 1) CHECK de status: descobre pelo catálogo (o nome auto-gerado pode variar) e recria com o valor novo.
DO $$
DECLARE c record;
BEGIN
  FOR c IN
    SELECT conname FROM pg_constraint
     WHERE conrelid = 'public.crawler_queue'::regclass
       AND contype = 'c'
       AND pg_get_constraintdef(oid) ILIKE '%status%'
       AND pg_get_constraintdef(oid) ILIKE '%pendente%'
  LOOP
    EXECUTE format('ALTER TABLE public.crawler_queue DROP CONSTRAINT %I', c.conname);
  END LOOP;
END $$;

ALTER TABLE public.crawler_queue
  ADD CONSTRAINT crawler_queue_status_check
  CHECK (status IN ('pendente','processando','ok','erro','segredo_justica'));

-- 2) RPC que o worker chama ao dar skip. Mesmo contrato de complete_crawler_job (SECURITY DEFINER,
--    sem log em crawler_execucoes_log — o CHECK de `resultado` ali só aceita 'ok'/'erro').
CREATE OR REPLACE FUNCTION public.skip_crawler_job(p_id uuid, p_motivo text DEFAULT NULL)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  UPDATE crawler_queue
     SET status = 'segredo_justica', erro = p_motivo, erro_categoria = NULL, updated_at = NOW()
   WHERE id = p_id;
$$;

REVOKE ALL ON FUNCTION public.skip_crawler_job(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.skip_crawler_job(uuid, text) TO authenticated, service_role;

-- 3) crawler_queue_status_counts já agrupa por status (select status, count(*) ... group by status),
--    então o novo valor aparece sozinho. Nada a mudar.

NOTIFY pgrst, 'reload schema';
