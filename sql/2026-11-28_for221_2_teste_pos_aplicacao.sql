-- =====================================================================================================
-- FOR-221 — Teste pós-aplicação (rodar no SQL Editor DEPOIS do 1_revoke_e_guards).
--
-- Um único DO que TERMINA EM RAISE EXCEPTION com o relatório (o SQL Editor só mostra o último resultado, e a
-- exceção desfaz qualquer escrita — rollback por construção). Leia a mensagem de erro: é o relatório.
--   "FOR-221 TESTE: 0 falha(s)" no topo = tudo certo.
--
-- Simula cada chamador trocando o papel (set_config('role')) e os claims do JWT (request.jwt.claims), como o
-- PostgREST faz. Chamadas escolhidas para serem LEVES em produção:
--   contar_processos_incidente(p_q => '00')  → menos de 3 dígitos vira `and false` (count instantâneo)
--   coleta_config_listar()                   → tabela pequena
--   skip_crawler_job(uuid zero)              → UPDATE por PK que não casa nada
--   claim_crawler_jobs(0)                    → LIMIT 0, não reivindica job
--   as "negado" nem executam (o Postgres barra no privilégio antes).
--
-- FOR-226: depois de sql/2026-11-28_for220_3_grid_p_carteira_id.sql, a grid, o contador e os dois combos de ente
-- devedor ficam na classe 'admin_ou_parceiro' (guard assert_admin_or_parceiro). Este teste detecta a classe:
-- o parceiro passa a esperar 'ok' na grid e a varredura cobre a classe nova (sem papel e crawler → forbidden).
-- Antes da FOR-226 o comportamento é o mesmo de sempre.
-- =====================================================================================================

-- Timeouts: se algum guard estiver inefetivo, a varredura executaria o corpo real com argumentos null (desfeito no
-- RAISE final, mas segurando locks até lá). Estes limites cortam isso cedo.
begin;  -- set local: os limites morrem com a transação (que o RAISE final aborta)
set local statement_timeout = '30s';
set local lock_timeout = '2s';

do $for221_teste$
declare
  c        record;
  v_rep    text := '';
  v_falhas integer := 0;
  v_ok     integer := 0;
  v_got    text;
  v_state  text;
  v_msg    text;
  v_n      integer;
  k_admin  constant text := '{"role":"authenticated","app_metadata":{"role":"admin"}}';
  k_crawl  constant text := '{"role":"authenticated","app_metadata":{"role":"crawler"}}';
  k_parc   constant text := '{"role":"authenticated","app_metadata":{"role":"parceiro"}}';
  k_semp   constant text := '{"role":"authenticated","app_metadata":{"provider":"email"}}';
  k_anon   constant text := '{"role":"anon"}';
  k_srv    constant text := '{"role":"service_role"}';
  k_zero   constant text := $$'00000000-0000-0000-0000-000000000000'::uuid$$;
  v_226    boolean := false;   -- FOR-226 aplicada (classe admin_ou_parceiro existe)
begin
  if to_regclass('for221_backup.classificacao') is not null then
    execute $q$select exists (select 1 from for221_backup.classificacao where classe = 'admin_ou_parceiro')$q$ into v_226;
  end if;
  for c in
    select * from (values
      -- cenário,               papel PG,        claims, função (presença),          chamada,                                                         esperado
      ('anon',                  'anon',          k_anon, 'contar_processos_incidente', $$select public.contar_processos_incidente(p_q => '00')$$,        'negado'),
      ('anon',                  'anon',          k_anon, 'buscar_processo_detalhe',  format('select public.buscar_processo_detalhe(%s)', k_zero),     'negado'),
      ('anon',                  'anon',          k_anon, 'lookup_precatorios_lote',  $$select count(*) from public.lookup_precatorios_lote(array[]::text[])$$, 'negado'),
      ('anon',                  'anon',          k_anon, 'precatorios_delete_fonte', $$select public.precatorios_delete_fonte('__for221_teste__')$$,  'negado'),
      ('anon',                  'anon',          k_anon, 'claim_crawler_jobs',       $$select count(*) from public.claim_crawler_jobs(0)$$,            'negado'),
      ('anon',                  'anon',          k_anon, 'coleta_config_listar',     $$select count(*) from public.coleta_config_listar()$$,           'negado'),
      ('anon',                  'anon',          k_anon, 'is_admin',                 $$select public.is_admin()$$,                                     'negado'),
      ('admin',                 'authenticated', k_admin,'contar_processos_incidente', $$select public.contar_processos_incidente(p_q => '00')$$,       'ok'),
      ('admin',                 'authenticated', k_admin,'coleta_config_listar',     $$select count(*) from public.coleta_config_listar()$$,           'ok'),
      ('admin',                 'authenticated', k_admin,'skip_crawler_job',         format('select public.skip_crawler_job(%s, %L)', k_zero, 'FOR-221 teste'), 'ok'),
      ('admin',                 'authenticated', k_admin,'refresh_mv_partes_passivas_mais_comuns', $$select public.refresh_mv_partes_passivas_mais_comuns()$$, 'negado'),
      ('admin',                 'authenticated', k_admin,'is_admin',                 $$select 1 where public.is_admin()$$,                             'ok'),
      ('crawler',               'authenticated', k_crawl,'claim_crawler_jobs',       $$select count(*) from public.claim_crawler_jobs(0)$$,            'ok'),
      ('crawler',               'authenticated', k_crawl,'skip_crawler_job',         format('select public.skip_crawler_job(%s, %L)', k_zero, 'FOR-221 teste'), 'ok'),
      ('crawler',               'authenticated', k_crawl,'contar_processos_incidente', $$select public.contar_processos_incidente(p_q => '00')$$,       'forbidden'),
      ('crawler',               'authenticated', k_crawl,'coleta_config_set_enabled', $$select public.coleta_config_set_enabled('__for221_teste__', true)$$, 'forbidden'),
      ('crawler',               'authenticated', k_crawl,'coleta_config_listar',     $$select count(*) from public.coleta_config_listar()$$,           'forbidden'),
      ('parceiro',              'authenticated', k_parc, 'contar_processos_incidente', $$select public.contar_processos_incidente(p_q => '00')$$,       case when v_226 then 'ok' else 'forbidden' end),
      ('parceiro',              'authenticated', k_parc, 'skip_crawler_job',         format('select public.skip_crawler_job(%s, %L)', k_zero, 'FOR-221 teste'), 'forbidden'),
      ('login sem papel',       'authenticated', k_semp, 'contar_processos_incidente', $$select public.contar_processos_incidente(p_q => '00')$$,       'forbidden'),
      ('service_role',          'service_role',  k_srv,  'contar_processos_incidente', $$select public.contar_processos_incidente(p_q => '00')$$,       'ok'),
      ('service_role',          'service_role',  k_srv,  'coleta_config_listar',     $$select count(*) from public.coleta_config_listar()$$,           'ok'),
      ('postgres sem JWT (cron)','none',         '',     'contar_processos_incidente', $$select public.contar_processos_incidente(p_q => '00')$$,       'ok'),
      ('postgres sem JWT (cron)','none',         '',     'is_internal_call',         $$select 1 where public.is_internal_call()$$,                     'ok')
    ) as t(cenario, papel, claims, fn, chamada, esperado)
  loop
    if not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname = c.fn) then
      v_rep := v_rep || format(E'\n·  %-24s %-40s ausente (pulado)', c.cenario, c.fn);
      continue;
    end if;

    begin
      perform set_config('request.jwt.claims', c.claims, true);
      perform set_config('role', c.papel, true);
      execute c.chamada;
      v_got := 'ok';
      perform set_config('role', 'none', true);
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
      v_got := case
                 when v_state = '42501' and v_msg like 'permission denied%' then 'negado'
                 when v_state = '42501' and v_msg = 'forbidden'             then 'forbidden'
                 else 'erro ' || v_state || ': ' || left(v_msg, 120)
               end;
    end;
    perform set_config('role', 'none', true);
    perform set_config('request.jwt.claims', '', true);

    if v_got = c.esperado then
      v_ok := v_ok + 1;
      v_rep := v_rep || format(E'\n✔  %-24s %-40s %s', c.cenario, c.fn, v_got);
    else
      v_falhas := v_falhas + 1;
      v_rep := v_rep || format(E'\n✘  %-24s %-40s esperado=%s obtido=%s', c.cenario, c.fn, c.esperado, v_got);
    end if;
  end loop;

  -- Varredura: TODA função com guard chamada por um login sem papel (e as de admin pelo crawler) tem de
  -- responder 'forbidden'. Argumentos todos null — o guard roda antes de qualquer acesso a dado. Pega guard
  -- ausente, removido por um redeploy, ou injetado num lugar que não executa.
  if to_regclass('for221_backup.classificacao') is not null then
    for c in
      select p.oid::regprocedure::text as fn, cl.classe,
             format('select %s(%s)', p.oid::regproc,
                    coalesce((select string_agg('null', ', ') from generate_series(1, p.pronargs)), '')) as chamada
        from pg_proc p
        join for221_backup.classificacao cl on cl.nome = p.proname and cl.classe in ('admin', 'worker', 'admin_ou_parceiro')
       where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
       order by 1
    loop
      foreach v_got in array case when c.classe in ('admin', 'admin_ou_parceiro') then array[k_semp, k_crawl] else array[k_semp] end loop
        begin
          perform set_config('request.jwt.claims', v_got, true);
          perform set_config('role', 'authenticated', true);
          execute c.chamada;
          v_state := 'ok';
          perform set_config('role', 'none', true);
        exception when others then
          get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
          if v_state = '42501' and v_msg = 'forbidden' then v_state := 'forbidden';
          else v_state := 'erro ' || v_state || ': ' || left(v_msg, 100); end if;
        end;
        perform set_config('role', 'none', true);
        perform set_config('request.jwt.claims', '', true);
        if v_state = 'forbidden' then
          v_ok := v_ok + 1;
        else
          v_falhas := v_falhas + 1;
          v_rep := v_rep || format(E'\n✘  varredura %-40s %s → esperado forbidden, obtido %s', c.fn,
                                   case when v_got = k_crawl then 'crawler' else 'sem papel' end, v_state);
        end if;
      end loop;
    end loop;
    v_rep := v_rep || format(E'\n·  varredura do guard: %s funções (admin e admin_ou_parceiro: sem papel + crawler; worker: sem papel)',
      (select count(*) from pg_proc p join for221_backup.classificacao cl on cl.nome = p.proname
        where p.pronamespace = 'public'::regnamespace and p.prokind = 'f' and cl.classe in ('admin', 'worker', 'admin_ou_parceiro')));
  end if;

  -- Inventário de privilégios (catálogo)
  select count(*) into v_n
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace and pg_get_userbyid(p.proowner) = 'postgres' and p.prokind = 'f'
     and has_function_privilege('anon', p.oid, 'execute');
  if v_n = 0 then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  catálogo: 0 funções de public (dono postgres) executáveis por anon';
  else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  catálogo: %s funções ainda executáveis por anon', v_n); end if;

  select count(*) into v_n
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace and pg_get_userbyid(p.proowner) = 'postgres' and p.prokind = 'f'
     and has_function_privilege('authenticated', p.oid, 'execute');
  v_rep := v_rep || format(E'\n·  catálogo: %s funções executáveis por authenticated (informativo; em 2026-11-28 eram 56: 54 com guard + is_admin + is_admin_or_crawler; a FOR-222 somou as RPCs carteira_* e os helpers de parceiro, a FOR-229 somou resumo_descobertas_mv)', v_n);

  if to_regclass('cron.job_run_details') is not null then
    execute $q$select count(*) from cron.job_run_details
                where start_time > now() - interval '30 minutes' and status = 'failed'$q$ into v_n;
    v_rep := v_rep || format(E'\n·  pg_cron: %s execuções com status failed nos últimos 30 min (esperado 0)', v_n);
  end if;

  raise exception E'FOR-221 TESTE: % falha(s), % ok\n%', v_falhas, v_ok, v_rep;
end
$for221_teste$;

rollback;  -- só alcançado se o DO não levantar (não deveria)
