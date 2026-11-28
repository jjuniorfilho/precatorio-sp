-- =====================================================================================================
-- FOR-225 — Teste pós-aplicação (rodar no SQL Editor DEPOIS de sql/2026-11-28_for225_rls_admin_ou_crawler.sql).
--
-- Um único DO que TERMINA EM RAISE EXCEPTION com o relatório (o SQL Editor só mostra o último resultado, e a
-- exceção desfaz qualquer escrita — rollback por construção). Leia a mensagem de erro: é o relatório.
--   "FOR-225 TESTE: 0 falha(s)" no topo = tudo certo.
--
-- Simula cada chamador como o PostgREST faz: set_config('role') + request.jwt.claims.
--   LEITURA (13 tabelas): select 1 from <tabela> limit 1 → visível (1) ou não (0). Esperado: admin, crawler e
--     service_role veem o mesmo que o postgres; parceiro, login sem papel e anon veem 0.
--   ESCRITA (só em coleta_runs, tabela de log): admin/crawler/service_role inserem uma linha de teste
--     (rotina '__for225_teste__'), alteram e apagam ESSA linha, num sub-bloco que é desfeito na hora; parceiro, sem
--     papel e anon: INSERT → 42501 (RLS) e UPDATE/DELETE de uma linha REAL → 0 linhas afetadas (invisível).
--   Nada toca linha real de forma persistente; tudo é LIMIT 1 / por PK.
-- =====================================================================================================

begin;  -- set local: os limites morrem com a transação (que o RAISE final aborta)
set local statement_timeout = '30s';
set local lock_timeout = '2s';

do $for225_teste$
declare
  v_tabelas  constant text[] := array['andamentos','classificacao_regras','coleta_config','coleta_runs','cumprimentos',
                                      'djen_advogados','djen_depre','djen_dias','djen_link_diag','eproc_pendentes',
                                      'incidentes','partes','processos'];
  k_admin    constant text := '{"role":"authenticated","app_metadata":{"role":"admin"}}';
  k_crawl    constant text := '{"role":"authenticated","app_metadata":{"role":"crawler"}}';
  k_parc     constant text := '{"role":"authenticated","app_metadata":{"role":"parceiro"}}';
  k_semp     constant text := '{"role":"authenticated","app_metadata":{"provider":"email"}}';
  k_anon     constant text := '{"role":"anon"}';
  k_srv      constant text := '{"role":"service_role"}';
  c          record;
  v_t        text;
  v_base     jsonb := '{}';
  v_ctid     jsonb := '{}';   -- uma linha real por tabela (lida como dono), testada por ctid: Tid Scan instantâneo
  v_tid      tid;
  v_vis      integer;
  v_esp      integer;
  v_run      uuid;
  v_new      uuid;
  v_ins      text;
  v_upd      integer;
  v_del      integer;
  v_rep      text := '';
  v_falhas   integer := 0;
  v_ok       integer := 0;
  v_state    text;
  v_msg      text;
begin
  -- ---- pré-condições ---------------------------------------------------------------------------------
  if to_regprocedure('public.is_admin_or_crawler()') is null then
    raise exception 'FOR-225 TESTE: public.is_admin_or_crawler() não existe — FOR-221 não aplicada.';
  end if;
  v_rep := v_rep || E'\n-- policies (tabela: policy | qual):';
  foreach v_t in array v_tabelas loop
    select string_agg(policyname || ' | ' || coalesce(qual, '∅'), ' ; ') into v_msg
      from pg_policies where schemaname = 'public' and tablename = v_t;
    v_rep := v_rep || format(E'\n   %-22s %s', v_t, coalesce(v_msg, 'NENHUMA'));
  end loop;

  -- ---- informativo: quem vai bater nas policies -------------------------------------------------------
  if to_regclass('auth.users') is not null then
    execute $q$select string_agg(coalesce(r, '(sem papel)') || '=' || n, ', ' order by r)
                 from (select raw_app_meta_data ->> 'role' as r, count(*) as n from auth.users group by 1) s$q$
       into v_msg;
    v_rep := v_rep || E'\n-- logins por app_metadata.role (o worker TEM de estar em crawler ou admin): ' || coalesce(v_msg, '-');
  end if;
  -- funções SECURITY INVOKER executáveis por authenticated que citam as 13 tabelas: rodam com a RLS de quem chama
  -- (parceiro → 0 linhas). Só para conferência; triggers/cron não entram aqui se não tiverem EXECUTE.
  select string_agg(p.oid::regprocedure::text, ', ') into v_msg
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace and not p.prosecdef and p.prokind = 'f'
     and p.prorettype <> 'trigger'::regtype
     and has_function_privilege('authenticated', p.oid, 'EXECUTE')
     and p.prosrc ~* ('\m(' || array_to_string(v_tabelas, '|') || ')\M');
  v_rep := v_rep || E'\n-- funções invoker executáveis por authenticated que citam as tabelas: ' || coalesce(v_msg, 'nenhuma');

  -- ---- linha de base (como postgres: dono, BYPASSRLS) ------------------------------------------------
  foreach v_t in array v_tabelas loop
    -- Uma linha real (como dono, BYPASSRLS) e depois cada papel lê ESSA linha por ctid. Antes era
    -- `select 1 from t limit 1` também para os papéis sem acesso: com a policy negando, o Postgres
    -- varre a tabela inteira para concluir "0 linhas" e `andamentos` (milhões) estourava o
    -- statement_timeout em prod (2026-11-28). Por ctid é Tid Scan: instantâneo e prova a mesma regra.
    execute format('select ctid from public.%I limit 1', v_t) into v_tid;
    v_vis := case when v_tid is null then 0 else 1 end;
    v_base := v_base || jsonb_build_object(v_t, v_vis);
    if v_tid is not null then v_ctid := v_ctid || jsonb_build_object(v_t, v_tid::text); end if;
    if v_vis = 0 then
      v_rep := v_rep || format(E'\n·  %s está VAZIA: a leitura dela não prova nada (não testado)', v_t);
    end if;
  end loop;
  -- linha real para o UPDATE/DELETE de quem não pode: evita run 'running' (o worker pode estar atualizando)
  select id into v_run from public.coleta_runs where status <> 'running' limit 1;

  -- ---- matriz ----------------------------------------------------------------------------------------
  for c in
    select * from (values
      ('admin',           'authenticated', k_admin, true),
      ('crawler',         'authenticated', k_crawl, true),
      ('service_role',    'service_role',  k_srv,   true),
      ('parceiro',        'authenticated', k_parc,  false),
      ('login sem papel', 'authenticated', k_semp,  false),
      ('anon',            'anon',          k_anon,  false)
    ) as t(cenario, papel, claims, pode)
  loop
    v_rep := v_rep || format(E'\n-- %s (pode = %s)', c.cenario, c.pode);

    -- leitura
    foreach v_t in array v_tabelas loop
      v_esp := case when c.pode then (v_base ->> v_t)::int else 0 end;
      -- ctid fresco, lido como dono logo antes de trocar o papel: o worker pode atualizar a linha
      -- (ctid muda) entre a linha de base e aqui, o que daria falso "admin não vê".
      if v_ctid ? v_t then
        execute format('select ctid from public.%I limit 1', v_t) into v_tid;
      end if;
      begin
        perform set_config('request.jwt.claims', c.claims, true);
        perform set_config('role', c.papel, true);
        if v_ctid ? v_t and v_tid is not null then
          execute format('select count(*) from public.%I where ctid = %L::tid', v_t, v_tid::text) into v_vis;
        else
          v_vis := 0;  -- tabela vazia: nada a provar (já sinalizado na linha de base)
        end if;
        v_msg := v_vis::text;
        raise exception using errcode = 'P0001', message = '__for225_volta__';
      exception when others then
        if sqlerrm <> '__for225_volta__' then
          get stacked diagnostics v_state = returned_sqlstate;
          -- sem GRANT (permission denied) também é "não vê nada" para quem não pode
          v_msg := case when not c.pode and v_state = '42501' then '0'
                        else 'erro ' || v_state || ': ' || sqlerrm end;
        end if;
      end;
      if v_msg = v_esp::text then
        v_ok := v_ok + 1;
      else
        v_falhas := v_falhas + 1;
        v_rep := v_rep || format(E'\n✘  SELECT %-22s esperado %s, veio %s', v_t, v_esp, v_msg);
      end if;
    end loop;

    -- escrita (coleta_runs)
    v_ins := null; v_upd := null; v_del := null;
    begin
      perform set_config('request.jwt.claims', c.claims, true);
      perform set_config('role', c.papel, true);
      begin
        insert into public.coleta_runs (rotina) values ('__for225_teste__') returning id into v_new;
        v_ins := 'ok';
        update public.coleta_runs set detalhe = '{"for225":true}' where id = v_new;
        get diagnostics v_upd = row_count;
        delete from public.coleta_runs where id = v_new;
        get diagnostics v_del = row_count;
      exception when others then
        get stacked diagnostics v_state = returned_sqlstate;
        v_ins := case when v_state = '42501' then 'negado' else 'erro ' || v_state || ': ' || sqlerrm end;
        -- sem INSERT: tenta alterar/apagar uma linha REAL (invisível → 0 linhas)
        if v_run is not null then
          begin
            update public.coleta_runs set status = status where id = v_run;
            get diagnostics v_upd = row_count;
            delete from public.coleta_runs where id = v_run;
            get diagnostics v_del = row_count;
          exception when insufficient_privilege then   -- sem GRANT: também é "negado"
            v_upd := 0; v_del := 0;
          end;
        end if;
      end;
      raise exception using errcode = 'P0001', message = '__for225_volta__';   -- desfaz tudo do cenário
    exception when others then
      if sqlerrm <> '__for225_volta__' then
        get stacked diagnostics v_state = returned_sqlstate;
        v_ins := coalesce(v_ins, '') || ' / erro ' || v_state || ': ' || sqlerrm;
      end if;
    end;

    if (c.pode and v_ins = 'ok' and v_upd = 1 and v_del = 1)
       or (not c.pode and v_ins = 'negado' and coalesce(v_upd, 0) = 0 and coalesce(v_del, 0) = 0) then
      v_ok := v_ok + 1;
      v_rep := v_rep || format(E'\n✔  escrita coleta_runs: insert=%s update=%s delete=%s', v_ins, v_upd, v_del);
    else
      v_falhas := v_falhas + 1;
      v_rep := v_rep || format(E'\n✘  escrita coleta_runs: insert=%s update=%s delete=%s', v_ins, v_upd, v_del);
    end if;
  end loop;

  raise exception E'FOR-225 TESTE: % falha(s), % ok\n-- linha de base (postgres, 1 = tabela tem linha): %',
    v_falhas, v_ok, v_base::text || v_rep;
end
$for225_teste$;

rollback;
