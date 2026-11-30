-- =====================================================================================================
-- FOR-228 — Teste pós-aplicação (rodar no SQL Editor DEPOIS de sql/2026-11-30_for228_mv_advogado_carteira_refresh.sql).
--
-- Só leitura. Um único DO que TERMINA EM RAISE EXCEPTION com o relatório (o SQL Editor só mostra o último
-- resultado). Leia a mensagem de erro: é o relatório. "FOR-228 TESTE: 0 falha(s)" no topo = tudo certo.
-- Rodado antes do primeiro :07/:37 depois da aplicação, o último item sai como "ainda não rodou" (não é falha);
-- rode de novo depois do tick para ver o primeiro "succeeded".
-- Nada aqui varre a MV inteira: só catálogo, cron.job e as últimas linhas de cron.job_run_details do job.
-- =====================================================================================================

do $for228_teste$
declare
  v_rep    text := '';
  v_falhas integer := 0;
  v_ok     integer := 0;
  c        record;
  v_job    record;
  v_run    record;
  v_cmd    text := 'select public.refresh_mv_advogado_carteira();';
begin
  select j.jobid, j.schedule, j.command, j.active into v_job
    from cron.job j where j.jobname = 'refresh-mv-advogado-carteira';

  for c in select * from (values
      ('índice mv_advogado_carteira_adv_key_uidx existe, é único, sem WHERE, só adv_key',
       exists (select 1 from pg_index x
                where x.indexrelid = to_regclass('public.mv_advogado_carteira_adv_key_uidx')
                  and x.indrelid = to_regclass('public.mv_advogado_carteira')
                  and x.indisunique and x.indisvalid and x.indpred is null and x.indexprs is null
                  and x.indnatts = 1
                  and (select a.attname from pg_attribute a
                        where a.attrelid = x.indrelid and a.attnum = x.indkey[0]) = 'adv_key')),
      ('job refresh-mv-advogado-carteira: ativo, 7,37 * * * *, chama a wrapper',
       v_job.jobid is not null and v_job.active and v_job.schedule = '7,37 * * * *' and btrim(v_job.command) = v_cmd),
      ('jobs refresh-mv-advogados e refresh-advogados desagendados',
       not exists (select 1 from cron.job where jobname in ('refresh-mv-advogados', 'refresh-advogados'))),
      ('um único job do pg_cron atualiza mv_advogado_carteira',
       (select count(*) from cron.job
         where command ~* 'refresh[[:space:]]+materialized[[:space:]]+view[^;]*mv_advogado_carteira'
            or command ~* 'refresh_mv_advogado') = 1),
      ('MV sem privilégio para anon/authenticated (critical-rules 1c)',
       not has_table_privilege('anon', 'public.mv_advogado_carteira', 'select')
       and not has_table_privilege('authenticated', 'public.mv_advogado_carteira', 'select')),
      ('wrappers de refresh sem EXECUTE para anon/authenticated',
       (select count(*) from pg_proc p where p.pronamespace = 'public'::regnamespace
          and p.proname in ('refresh_mv_advogado_carteira', 'refresh_mv_advogados')
          and (has_function_privilege('anon', p.oid, 'execute')
               or has_function_privilege('authenticated', p.oid, 'execute'))) = 0)
    ) as t(nome, passou)
  loop
    if coalesce(c.passou, false) then
      v_ok := v_ok + 1; v_rep := v_rep || format(E'\n✔  %s', c.nome);
    else
      v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  %s', c.nome);
    end if;
  end loop;

  if v_job.jobid is null then
    v_rep := v_rep || E'\n·  job consolidado ausente: execuções não conferidas';
  else
    select d.status, d.start_time, d.end_time, left(d.return_message, 160) as msg into v_run
      from cron.job_run_details d
     where d.jobid = v_job.jobid and d.command = v_job.command
       -- exclui o agendamento ANTIGO (12:00 UTC, minuto 0): o jobid 8 já rodava este MESMO comando e falhava todo
       -- dia desde 27/07. Linha sem start_time (pg_cron: "job startup timeout") ou que escorregou para :08 CONTA.
       and coalesce(extract(minute from d.start_time at time zone 'UTC'), -1) <> 0
     order by d.runid desc limit 1;
    if v_run.status is null then
      v_rep := v_rep || E'\n·  job consolidado ainda não rodou com o comando novo (rode este teste de novo depois do próximo :07/:37)';
    elsif v_run.status = 'succeeded' then
      v_ok := v_ok + 1;
      v_rep := v_rep || format(E'\n✔  última execução: succeeded em %s (%s s)', v_run.start_time,
                               round(extract(epoch from v_run.end_time - v_run.start_time)));
    elsif v_run.status in ('starting', 'running') then
      v_rep := v_rep || format(E'\n·  execução em andamento desde %s', v_run.start_time);
    else
      v_falhas := v_falhas + 1;
      v_rep := v_rep || format(E'\n✘  última execução: %s em %s — %s', v_run.status, v_run.start_time, v_run.msg);
    end if;
  end if;

  raise exception E'FOR-228 TESTE: % falha(s), % ok\n%', v_falhas, v_ok, v_rep;
end
$for228_teste$;
