-- enfileira_sem_titular_tick: quarentena longa para ficha restrita (segredo_justica).
--
-- Evidência (28/11/2026): nas últimas 24h entraram 43.653 jobs .0500, todos de CNJs distintos (sem reenfileiramento
-- dentro do dia) e ~96% terminaram em segredo_justica: o e-SAJ exige senha, o titular nunca vem e o CNJ continua
-- "sem titular", então volta a ser candidato a cada v_quarentena_dias (14). É trabalho inútil (~40 mil consultas/dia
-- ao e-SAJ) e pesa no limite de IP dos workers comuns.
--
-- Mudança: quem JÁ teve job em 'segredo_justica' nunca mais é candidato (ficha restrita não volta a ser pública).
-- A marca é o histórico de crawler_queue (status existe desde 2026-11-05; antes disso a ficha restrita terminava
-- em 'erro' e segue a quarentena de 14 dias até um job novo terminar em segredo_justica).
-- Para liberar um CNJ de novo: apagar/alterar o job 'segredo_justica' dele. O resto (erro, ok pós-#50,
-- pendente/processando) segue como antes. Mesmo teto, lote e cron.
-- Mesma assinatura e retorno; CREATE OR REPLACE. Não altera dados existentes.
--
-- Antes de aplicar, dimensionar (somente leitura):
--   select count(*) filter (where d.titular_nome is null and d.cnj is not null) sem_titular,
--          count(*) filter (where d.titular_nome is null and exists (
--              select 1 from crawler_queue q where q.processo_codigo = d.cnj and q.status = 'segredo_justica')) ja_segredo
--     from djen_depre d;
--
-- ROLLBACK: reaplicar 2026-10-27_enfileira_sem_titular_gradual.sql (a parte do create or replace function).
-- Kill switch do cron: select cron.unschedule('enfileira-sem-titular');

create or replace function public.enfileira_sem_titular_tick()
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_teto int := 150000;                 -- só adiciona se a fila backfill pendente estiver abaixo disso
  v_lote int := 2000;                   -- máximo de jobs por tick
  v_quarentena_dias int := 14;          -- não re-enfileira quem já teve job recente
  v_corte timestamptz := '2026-10-26 12:10+00';  -- deploy do #50 (ver versão original)
  v_pend int;
  v_n int := 0;
begin
  if not pg_try_advisory_lock(hashtext('enfileira_sem_titular')) then
    return 0; -- tick anterior ainda rodando
  end if;

  begin
    select count(*) into v_pend from crawler_queue where status = 'pendente' and origem = 'backfill';
    if v_pend < v_teto then
      select count(*) into v_n from (
        select public.enqueue_crawler_job_forcado(a.cnj, 'backfill')
          from (
            select d.cnj
              from djen_depre d
             where d.titular_nome is null
               and d.cnj is not null
               and not exists (
                     select 1 from crawler_queue q
                      where q.processo_codigo = d.cnj
                        and (q.status in ('pendente','processando')
                             or q.status = 'segredo_justica'   -- ficha restrita: nunca mais entra (sem prazo)
                             or (q.updated_at > now() - make_interval(days => v_quarentena_dias)
                                 and (q.status <> 'ok' or q.updated_at >= v_corte))))
             order by d.id
             limit v_lote
          ) a
      ) t;
    end if;
  exception when others then
    perform pg_advisory_unlock(hashtext('enfileira_sem_titular'));
    raise;
  end;

  perform pg_advisory_unlock(hashtext('enfileira_sem_titular'));
  return v_n;
end;
$$;
