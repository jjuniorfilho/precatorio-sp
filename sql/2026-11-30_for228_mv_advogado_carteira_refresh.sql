-- =====================================================================================================
-- FOR-228 — Um único refresh CONCORRENTE para public.mv_advogado_carteira (módulo Advogados).
--
-- Diagnóstico (2026-11-29/30, só leitura em produção):
--   * jobid 6  'refresh-mv-advogados'          15 * * * *   refresh_mv_advogados()          → concurrently → FALHA
--   * jobid 8  'refresh-mv-advogado-carteira'  0 12 * * *   refresh_mv_advogado_carteira()  → concurrently → FALHA
--   * jobid 7  'refresh-advogados'             */30 * * * * refresh SEM concurrently          → ok, ~74 s com
--     AccessExclusiveLock (leitura do módulo Advogados espera / toma lock_timeout a cada 30 min)
--   6 e 8 falham em toda execução desde 2026-07-27 23:15 UTC com "cannot refresh materialized view ... concurrently":
--   a MV foi recriada em ~27/07 fora do repo e perdeu o índice único que o SQL de 2026-06-29 criava
--   (sql/2026-06-29_refresh_mv_advogado_carteira_cron.sql). Os dados não ficaram congelados (o job 7 cobre).
--
-- O que este SQL faz (idempotente — pode rodar de novo):
--   1. Recria o índice único em adv_key (chave do GROUP BY da MV; nunca nula). Aborta se houver duplicata.
--   2. Reforça o revoke de anon/authenticated na MV (critical-rules 1c; hoje já está assim).
--   3. Consolida os 3 jobs em UM: 'refresh-mv-advogado-carteira', a cada 30 min nos minutos 07 e 37, chamando a
--      wrapper versionada public.refresh_mv_advogado_carteira() (refresh concurrently: não bloqueia leitura).
--      Desagenda 'refresh-mv-advogados' e 'refresh-advogados'.
--   Não roda refresh aqui (o concorrente pode levar minutos); o próximo tick (:07 ou :37) faz o primeiro.
--   public.refresh_mv_advogados() fica sem job (é fechada: sem EXECUTE para anon/authenticated) e não é dropada.
--
-- Como aplicar: SQL Editor do Supabase, o arquivo inteiro, FORA dos minutos :00 e :30 (o job 7 segura lock ~74 s
-- nesses minutos; com lock_timeout de 5 s a aplicação falharia limpa — é só rodar de novo). Depois de aplicado, o
-- refresh concorrente roda em :07 e :37 e segura ExclusiveLock por alguns minutos: reaplicar ou rodar o ROLLBACK
-- nesses minutos também falha por lock_timeout (sem efeito parcial) — rodar fora deles.
-- Depois: sql/2026-11-30_for228_teste_pos_aplicacao.sql (de preferência depois do próximo :07/:37).
--
-- ATENÇÃO para o futuro: se a MV for recriada (drop + create), recriar também o índice deste arquivo e o revoke.
-- =====================================================================================================

begin;
set local lock_timeout = '5s';
set local statement_timeout = '120s';

-- 1. Índice único (pré-requisito do REFRESH ... CONCURRENTLY) --------------------------------------------
do $for228_dup$
declare
  v_dup bigint;
begin
  if to_regclass('public.mv_advogado_carteira') is null then
    raise exception 'FOR-228: public.mv_advogado_carteira não existe';
  end if;
  -- índice com este nome mas errado (não único, inválido, outra coluna): o "if not exists" abaixo não o
  -- substituiria e o refresh concorrente seguiria falhando — aborta para alguém olhar.
  if to_regclass('public.mv_advogado_carteira_adv_key_uidx') is not null
     and not exists (select 1 from pg_index x
                      where x.indexrelid = to_regclass('public.mv_advogado_carteira_adv_key_uidx')
                        and x.indrelid = to_regclass('public.mv_advogado_carteira')
                        and x.indisunique and x.indisvalid and x.indpred is null and x.indexprs is null
                        and x.indnatts = 1
                        and (select a.attname from pg_attribute a
                              where a.attrelid = x.indrelid and a.attnum = x.indkey[0]) = 'adv_key') then
    raise exception 'FOR-228: já existe mv_advogado_carteira_adv_key_uidx mas não é unique válido só em adv_key — conferir';
  end if;
  if to_regclass('public.mv_advogado_carteira_adv_key_uidx') is null then
    select count(*) into v_dup
      from (select adv_key from public.mv_advogado_carteira group by adv_key having count(*) > 1) d;
    if v_dup > 0 then
      raise exception 'FOR-228: % adv_key duplicada(s) na mv_advogado_carteira — índice único não criado', v_dup;
    end if;
  end if;
end
$for228_dup$;

create unique index if not exists mv_advogado_carteira_adv_key_uidx
  on public.mv_advogado_carteira (adv_key);

-- 2. MV fechada para login (critical-rules 1c) --------------------------------------------------------------
revoke all on public.mv_advogado_carteira from anon, authenticated;

-- 3. Um job só ---------------------------------------------------------------------------------------------
do $for228_jobs$
declare
  v_nome text;
begin
  -- pg_cron: unschedule(nome) e schedule(nome, …) casam por (jobname, username). Job de outro dono faria o
  -- unschedule falhar ou o schedule criar um 2º job — aborta antes, com mensagem clara.
  if exists (select 1 from cron.job
              where jobname in ('refresh-mv-advogados', 'refresh-advogados', 'refresh-mv-advogado-carteira')
                and username <> current_user) then
    raise exception 'FOR-228: há job de refresh da MV com username diferente de % — conferir cron.job antes de aplicar',
      current_user;
  end if;
  foreach v_nome in array array['refresh-mv-advogados', 'refresh-advogados'] loop
    if exists (select 1 from cron.job where jobname = v_nome) then
      perform cron.unschedule(v_nome);
    end if;
  end loop;
end
$for228_jobs$;

-- pg_cron >= 1.3: schedule com nome existente ATUALIZA o job (mantém o jobid 8). O upsert não garante religar um
-- job desativado, então o alter_job deixa active explícito.
do $for228_sched$
declare
  v_id bigint;
begin
  v_id := cron.schedule('refresh-mv-advogado-carteira', '7,37 * * * *',
                        'select public.refresh_mv_advogado_carteira();');
  perform cron.alter_job(job_id := v_id, active := true);
end
$for228_sched$;

commit;

-- ROLLBACK (volta ao estado de 2026-11-30, inclusive os jobs que falham): copiar o bloco abaixo sem o "-- ".
-- ROLLBACK-BEGIN
-- begin;
-- set local lock_timeout = '5s';
-- select cron.schedule('refresh-mv-advogado-carteira', '0 12 * * *', 'select public.refresh_mv_advogado_carteira();');
-- select cron.schedule('refresh-mv-advogados', '15 * * * *', ' SELECT public.refresh_mv_advogados(); ');
-- select cron.schedule('refresh-advogados', '*/30 * * * *', 'refresh materialized view mv_advogado_carteira');
-- drop index if exists public.mv_advogado_carteira_adv_key_uidx;
-- commit;
-- ROLLBACK-END
