-- =====================================================================================================
-- FOR-232 / FOR-233 — Teste pós-aplicação (rodar no SQL Editor DEPOIS dos SQL 1 e 2 de 2026-11-29_for232_233_*).
--
-- Um único DO que TERMINA EM RAISE EXCEPTION com o relatório (o SQL Editor só mostra o último resultado, e a
-- exceção desfaz qualquer escrita — rollback por construção). Leia a mensagem de erro: é o relatório.
--   "FOR-232/233 TESTE: 0 falha(s)" no topo = tudo certo.
--
-- Simula cada chamador trocando o papel (set_config('role')) e os claims do JWT (request.jwt.claims), como o
-- PostgREST faz. Leve: nada varre tabela grande.
--   * Conta desativada: um usuário fictício é inserido em auth.users com banned_until no futuro (se o insert não
--     for aceito, usa um usuário existente que não é crawler e altera só o banned_until). Tudo dentro de um
--     sub-bloco desfeito na hora, e de novo pelo RAISE final. O mesmo id é testado com os claims admin, crawler e
--     parceiro, em 3 estados: desativada, reativada (banned_until no passado) e ativa (banned_until nulo).
--   * 13 tabelas da FOR-225: uma linha real por tabela lida como dono, depois cada papel lê ESSA linha por ctid
--     (Tid Scan). Desativada → 0; ativa → 1.
--   * Varredura do guard com a conta desativada: toda RPC classificada (admin / worker / admin_ou_parceiro) e toda
--     carteira_* executável por authenticated, com argumentos null → 'forbidden'.
--   * EXPLAIN das 13 tabelas como admin: a policy segue InitPlan (1x por statement), sem filtro por linha.
--   * FOR-233: catálogo, papéis, teto de lote e, se existir carteira, equivalência com carteira_listar/carteira_marcas.
-- Cria uma função auxiliar em pg_temp (desfeita junto com tudo no RAISE final).
-- =====================================================================================================

begin;  -- set local: os limites morrem com a transação (que o RAISE final aborta)
set local statement_timeout = '60s';
set local lock_timeout = '2s';

create function pg_temp.t232(p_papel text, p_claims text, p_sql text, p_valor boolean default false)
returns text
language plpgsql
as $t232$
declare
  v text;
  s text;
  m text;
begin
  perform set_config('request.jwt.claims', p_claims, true);
  perform set_config('role', p_papel, true);
  if p_valor then execute p_sql into v; else execute p_sql; end if;
  perform set_config('role', 'none', true);
  perform set_config('request.jwt.claims', '', true);
  return case when p_valor then coalesce(v, '∅') else 'ok' end;
exception when others then
  get stacked diagnostics s = returned_sqlstate, m = message_text;
  perform set_config('role', 'none', true);
  perform set_config('request.jwt.claims', '', true);
  return case
           when s = '42501' and m like 'permission denied%'      then 'negado'
           when s = '42501' and m = 'forbidden'                  then 'forbidden'
           when s = '42501' and m like 'new row violates row-level security%' then 'negado_rls'
           when m = 'lote_grande'                                then 'lote_grande'
           else 'erro ' || s || ': ' || left(m, 120)
         end;
end
$t232$;

do $for232_teste$
declare
  v_tabelas  constant text[] := array['andamentos','classificacao_regras','coleta_config','coleta_runs','cumprimentos',
                                      'djen_advogados','djen_depre','djen_dias','djen_link_diag','eproc_pendentes',
                                      'incidentes','partes','processos'];
  k_fake     constant uuid := '00000000-0000-0000-0000-00000000f232';
  k_outro    constant uuid := '00000000-0000-0000-0000-00000000f233';   -- não existe em auth.users (parceiro alheio)
  k_admin_at constant text := '{"sub":"00000000-0000-0000-0000-00000000a233","role":"authenticated","app_metadata":{"role":"admin"}}';
  k_semp     constant text := '{"sub":"00000000-0000-0000-0000-00000000d233","role":"authenticated","app_metadata":{"provider":"email"}}';
  k_anon     constant text := '{"role":"anon"}';
  k_srv      constant text := '{"role":"service_role"}';
  k_zero     constant text := $$'00000000-0000-0000-0000-000000000000'::uuid$$;
  v_uid      uuid;
  v_modo     text;
  k_adm      text;
  k_crawl    text;
  k_parc     text;
  k_parc_out text;
  c          record;
  e          record;
  v_t        text;
  v_tid      tid;
  v_ctid     jsonb := '{}';
  v_got      text;
  v_esp      text;
  v_line     text;
  v_init     boolean;
  v_porlinha boolean;
  v_rep      text := '';
  v_falhas   integer := 0;
  v_ok       integer := 0;
  v_n        integer;
  v_cart     record;
  v_ids      uuid[];
  v_dono     text;
  v_a        text;
  v_b        text;
begin
  -- ---- catálogo --------------------------------------------------------------------------------------
  for c in select * from (values
      ('helpers checam a conta desativada (is_admin, is_admin_or_crawler, is_parceiro)',
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
          and proname in ('is_admin', 'is_admin_or_crawler', 'is_parceiro')
          and position('_conta_desativada()' in prosrc) > 0) = 3),
      ('_conta_desativada(): security definer, só service_role',
       to_regprocedure('public._conta_desativada()') is not null
       and (select prosecdef from pg_proc where oid = to_regprocedure('public._conta_desativada()'))
       and not has_function_privilege('anon', 'public._conta_desativada()', 'execute')
       and not has_function_privilege('authenticated', 'public._conta_desativada()', 'execute')
       and has_function_privilege('service_role', 'public._conta_desativada()', 'execute')),
      ('helpers de papel: authenticated executa, anon não',
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
          and proname in ('is_admin', 'is_admin_or_crawler', 'is_parceiro', 'is_admin_or_parceiro')
          and has_function_privilege('authenticated', oid, 'execute')
          and not has_function_privilege('anon', oid, 'execute')) = 4),
      ('carteira_obter: retorno igual a carteira_listar',
       to_regprocedure('public.carteira_obter(uuid)') is not null
       and pg_get_function_result(to_regprocedure('public.carteira_obter(uuid)'))
           = pg_get_function_result(to_regprocedure('public.carteira_listar(uuid,boolean)'))),
      ('carteira_marcas_de: retorno igual a carteira_marcas',
       to_regprocedure('public.carteira_marcas_de(uuid,uuid[])') is not null
       and pg_get_function_result(to_regprocedure('public.carteira_marcas_de(uuid,uuid[])'))
           = pg_get_function_result(to_regprocedure('public.carteira_marcas(uuid[])'))),
      ('carteira_marcas(uuid[]) intacta (frontend no ar): 5 colunas, sem overload',
       pg_get_function_result(to_regprocedure('public.carteira_marcas(uuid[])'))
         = 'TABLE(incidente_id uuid, carteira_id uuid, nome text, tipo text, adicionado_em timestamp with time zone)'
       and (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and proname = 'carteira_marcas') = 1),
      ('carteira_obter / carteira_marcas_de: anon sem EXECUTE, authenticated com',
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
          and proname in ('carteira_obter', 'carteira_marcas_de')
          and has_function_privilege('authenticated', oid, 'execute')
          and not has_function_privilege('anon', oid, 'execute')) = 2),
      ('classificação: carteira_obter e carteira_marcas_de em admin_ou_parceiro; _conta_desativada helper',
       (select count(*) from for221_backup.classificacao
         where (nome in ('carteira_obter', 'carteira_marcas_de') and classe = 'admin_ou_parceiro')
            or (nome = '_conta_desativada' and classe = 'helper')) = 3)
    ) as t(nome, passou)
  loop
    if coalesce(c.passou, false) then
      v_ok := v_ok + 1; v_rep := v_rep || format(E'\n✔  %s', c.nome);
    else
      v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  %s', c.nome);
    end if;
  end loop;

  -- ---- linha de base das 13 tabelas (como dono; por ctid) ---------------------------------------------
  foreach v_t in array v_tabelas loop
    if to_regclass('public.' || v_t) is null then
      v_rep := v_rep || format(E'\n·  %s não existe (pulada)', v_t);
      continue;
    end if;
    execute format('select ctid from public.%I limit 1', v_t) into v_tid;
    if v_tid is null then
      v_rep := v_rep || format(E'\n·  %s está VAZIA: a leitura dela não prova nada (não testada)', v_t);
    else
      v_ctid := v_ctid || jsonb_build_object(v_t, v_tid::text);
    end if;
  end loop;

  -- ---- EXPLAIN: a policy continua InitPlan (1x por statement) ------------------------------------------
  foreach v_t in array v_tabelas loop
    continue when to_regclass('public.' || v_t) is null;
    v_init := false; v_porlinha := false;
    begin
      perform set_config('request.jwt.claims', k_admin_at, true);
      perform set_config('role', 'authenticated', true);
      for v_line in execute format('explain select 1 from public.%I', v_t) loop
        v_init := v_init or v_line ~ 'InitPlan';
        v_porlinha := v_porlinha or v_line ~ 'Filter: .*is_admin';
      end loop;
      perform set_config('role', 'none', true);
      perform set_config('request.jwt.claims', '', true);
    exception when others then
      perform set_config('role', 'none', true);
      perform set_config('request.jwt.claims', '', true);
      v_porlinha := true;
      v_rep := v_rep || format(E'\n   (explain %s: %s)', v_t, sqlerrm);
    end;
    if v_init and not v_porlinha then
      v_ok := v_ok + 1;
    else
      v_falhas := v_falhas + 1;
      v_rep := v_rep || format(E'\n✘  EXPLAIN %s: esperado InitPlan sem filtro por linha (initplan=%s porlinha=%s)', v_t, v_init, v_porlinha);
    end if;
  end loop;
  v_rep := v_rep || E'\n·  EXPLAIN das 13 tabelas como admin conferido (InitPlan, sem helper por linha)';

  -- ---- conta desativada simulada (sub-bloco desfeito) ---------------------------------------------------
  begin
    begin
      insert into auth.users (id, email, banned_until)
      values (k_fake, '__for232_teste__@invalid.local', now() + interval '1 hour');
      v_uid := k_fake; v_modo := 'usuário fictício inserido em auth.users';
    exception when others then
      -- de preferência um login sem papel ou parceiro (nunca crawler; admin só se não houver outro), ordem fixa
      select u.id into v_uid from auth.users u
       where coalesce(u.raw_app_meta_data ->> 'role', '') <> 'crawler'
         and (u.banned_until is null or u.banned_until <= now())
       order by (coalesce(u.raw_app_meta_data ->> 'role', '') = 'admin'), u.id
       limit 1;
      if v_uid is not null then
        update auth.users set banned_until = now() + interval '1 hour' where id = v_uid;
        v_modo := 'banned_until de um usuário existente (não crawler) alterado e desfeito';
      end if;
    end;
    if v_uid is null then
      v_falhas := v_falhas + 1;
      v_rep := v_rep || E'\n✘  não foi possível simular conta desativada (insert e update em auth.users falharam)';
      raise exception using errcode = 'P0001', message = '__for232_volta__';
    end if;
    v_rep := v_rep || format(E'\n·  simulação: %s; triggers de usuário em auth.users: %s', v_modo,
      coalesce((select string_agg(tgname, ', ') from pg_trigger
                 where tgrelid = 'auth.users'::regclass and not tgisinternal), 'nenhum'));

    k_adm   := format('{"sub":"%s","role":"authenticated","app_metadata":{"role":"admin"}}', v_uid);
    k_crawl := format('{"sub":"%s","role":"authenticated","app_metadata":{"role":"crawler"}}', v_uid);
    k_parc  := format('{"sub":"%s","role":"authenticated","app_metadata":{"role":"parceiro"}}', v_uid);

    for e in select * from (values
        ('desativada', now() + interval '1 hour', false),
        ('reativada',  now() - interval '1 hour', true),
        ('ativa',      null::timestamptz,         true)
      ) as t(estado, banned, pode)
    loop
      update auth.users set banned_until = e.banned where id = v_uid;
      v_rep := v_rep || format(E'\n-- conta %s', e.estado);
      for c in select * from (values
          ('admin',    k_adm,   'select public.is_admin()::text',             true,  e.pode::text, null::text),
          ('admin',    k_adm,   'select public.is_admin_or_crawler()::text',  true,  e.pode::text, null),
          ('admin',    k_adm,   'select public.is_admin_or_parceiro()::text', true,  e.pode::text, null),
          ('crawler',  k_crawl, 'select public.is_admin_or_crawler()::text',  true,  e.pode::text, null),
          ('crawler',  k_crawl, 'select public.is_admin()::text',             true,  'false',     null),
          ('parceiro', k_parc,  'select public.is_parceiro()::text',          true,  e.pode::text, null),
          ('parceiro', k_parc,  'select public.is_admin_or_parceiro()::text', true,  e.pode::text, null),
          ('parceiro', k_parc,  'select public.is_admin_or_crawler()::text',  true,  'false',     null),
          ('admin',    k_adm,   $$select public.contar_processos_incidente(p_q => '00')$$, false,
                                case when e.pode then 'ok' else 'forbidden' end, 'contar_processos_incidente'),
          ('admin',    k_adm,   'select count(*) from public.coleta_config_listar()', false,
                                case when e.pode then 'ok' else 'forbidden' end, 'coleta_config_listar'),
          ('admin',    k_adm,   'select count(*) from public.carteira_listar()', false,
                                case when e.pode then 'ok' else 'forbidden' end, 'carteira_listar'),
          ('crawler',  k_crawl, 'select count(*) from public.claim_crawler_jobs(0)', false,
                                case when e.pode then 'ok' else 'forbidden' end, 'claim_crawler_jobs'),
          ('crawler',  k_crawl, format('select public.skip_crawler_job(%s, %L)', k_zero, 'FOR-232 teste'), false,
                                case when e.pode then 'ok' else 'forbidden' end, 'skip_crawler_job'),
          ('parceiro', k_parc,  'select count(*) from public.carteira_listar()', false,
                                case when e.pode then 'ok' else 'forbidden' end, 'carteira_listar'),
          ('parceiro', k_parc,  'select count(*) from public.carteira_marcas(array[]::uuid[])', false,
                                case when e.pode then 'ok' else 'forbidden' end, 'carteira_marcas'),
          ('parceiro', k_parc,  $$select public.contar_processos_incidente(p_q => '00')$$, false,
                                case when e.pode then 'ok' else 'forbidden' end, 'contar_processos_incidente')
        ) as t(cenario, claims, chamada, valor, esperado, fn)
      loop
        if c.fn is not null and not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname = c.fn) then
          v_rep := v_rep || format(E'\n·  %-9s %s ausente (pulado)', c.cenario, c.fn);
          continue;
        end if;
        v_got := pg_temp.t232('authenticated', c.claims, c.chamada, c.valor);
        if v_got = c.esperado then
          v_ok := v_ok + 1;
          v_rep := v_rep || format(E'\n✔  %-9s %-62s %s', c.cenario, left(c.chamada, 62), v_got);
        else
          v_falhas := v_falhas + 1;
          v_rep := v_rep || format(E'\n✘  %-9s %-62s esperado=%s obtido=%s', c.cenario, left(c.chamada, 62), c.esperado, v_got);
        end if;
      end loop;

      -- 13 tabelas: leitura por ctid (admin e crawler) + escrita do crawler em coleta_runs
      v_n := 0;
      foreach v_t in array v_tabelas loop
        continue when not v_ctid ? v_t;
        execute format('select ctid from public.%I limit 1', v_t) into v_tid;   -- ctid fresco (o worker pode atualizar)
        continue when v_tid is null;
        foreach v_a in array array[k_adm, k_crawl, k_parc] loop
          v_esp := case when e.pode and v_a <> k_parc then '1' else '0' end;
          v_got := pg_temp.t232('authenticated', v_a,
                     format('select count(*) from public.%I where ctid = %L::tid', v_t, v_tid::text), true);
          if v_got = v_esp then
            v_ok := v_ok + 1; v_n := v_n + 1;
          else
            v_falhas := v_falhas + 1;
            v_rep := v_rep || format(E'\n✘  SELECT %-22s %s esperado %s, veio %s', v_t,
                                     case v_a when k_adm then 'admin' when k_crawl then 'crawler' else 'parceiro' end, v_esp, v_got);
          end if;
        end loop;
      end loop;
      v_rep := v_rep || format(E'\n·  13 tabelas: %s leituras por ctid conferidas (admin/crawler %s; parceiro 0)', v_n,
                               case when e.pode then '1' else '0' end);
      if to_regclass('public.coleta_runs') is not null then
        v_got := pg_temp.t232('authenticated', k_crawl, $$insert into public.coleta_runs (rotina) values ('__for232_teste__')$$);
        v_esp := case when e.pode then 'ok' else 'negado_rls' end;
        if v_got = v_esp then v_ok := v_ok + 1; v_rep := v_rep || format(E'\n✔  crawler insert coleta_runs %s', v_got);
        else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  crawler insert coleta_runs esperado=%s obtido=%s', v_esp, v_got); end if;
      end if;

      -- varredura do guard (só desativada): toda RPC classificada e toda carteira_* → forbidden
      if not e.pode then
        v_n := 0;
        for c in
          select p.oid::regprocedure::text as fn, coalesce(cl.classe, 'admin_ou_parceiro') as classe,
                 format('select %s(%s)', p.oid::regproc,
                        coalesce((select string_agg('null', ', ') from generate_series(1, p.pronargs)), '')) as chamada
            from pg_proc p
            left join for221_backup.classificacao cl on cl.nome = p.proname
           where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
             and (cl.classe in ('admin', 'worker', 'admin_ou_parceiro')
                  or (p.proname like 'carteira\_%' and has_function_privilege('authenticated', p.oid, 'execute')))
           order by 1
        loop
          foreach v_a in array case c.classe when 'admin' then array[k_adm]
                                             when 'worker' then array[k_adm, k_crawl]
                                             else array[k_adm, k_parc] end loop
            v_got := pg_temp.t232('authenticated', v_a, c.chamada);
            if v_got = 'forbidden' then
              v_ok := v_ok + 1; v_n := v_n + 1;
            else
              v_falhas := v_falhas + 1;
              v_rep := v_rep || format(E'\n✘  varredura %-40s %s desativado → esperado forbidden, obtido %s', c.fn,
                                       case v_a when k_adm then 'admin' when k_crawl then 'crawler' else 'parceiro' end, v_got);
            end if;
          end loop;
        end loop;
        v_rep := v_rep || format(E'\n·  varredura com conta desativada: %s chamadas forbidden (admin: admin; worker: admin+crawler; admin_ou_parceiro e carteira_*: admin+parceiro)', v_n);
      end if;
    end loop;

    raise exception using errcode = 'P0001', message = '__for232_volta__';   -- desfaz o usuário/ban simulado
  exception when others then
    if sqlerrm <> '__for232_volta__' then
      v_falhas := v_falhas + 1;
      v_rep := v_rep || format(E'\n✘  erro inesperado na simulação: %s', sqlerrm);
    end if;
  end;
  perform set_config('role', 'none', true);
  perform set_config('request.jwt.claims', '', true);

  -- ---- sem conta desativada: service_role e chamada interna seguem iguais ------------------------------
  for c in select * from (values
      ('service_role', 'service_role', k_srv, 'select public.is_admin()::text', true, 'true'),
      ('service_role', 'service_role', k_srv, $$select public.contar_processos_incidente(p_q => '00')$$, false, 'ok'),
      ('sem JWT (cron)', 'none', '', $$select public.contar_processos_incidente(p_q => '00')$$, false, 'ok'),
      ('sem JWT (cron)', 'none', '', 'select public.is_internal_call()::text', true, 'true'),
      ('login sem papel', 'authenticated', k_semp, 'select public.is_admin_or_crawler()::text', true, 'false'),
      ('anon', 'anon', k_anon, 'select public.is_admin()::text', true, 'negado')
    ) as t(cenario, papel, claims, chamada, valor, esperado)
  loop
    v_got := pg_temp.t232(c.papel, c.claims, c.chamada, c.valor);
    if v_got = c.esperado then
      v_ok := v_ok + 1; v_rep := v_rep || format(E'\n✔  %-15s %-55s %s', c.cenario, left(c.chamada, 55), v_got);
    else
      v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  %-15s %-55s esperado=%s obtido=%s', c.cenario, left(c.chamada, 55), c.esperado, v_got);
    end if;
  end loop;

  -- ---- FOR-233: papéis e erros --------------------------------------------------------------------------
  k_parc_out := format('{"sub":"%s","role":"authenticated","app_metadata":{"role":"parceiro"}}', k_outro);
  for c in select * from (values
      ('admin',           'authenticated', k_admin_at, 'select count(*) from public.carteira_obter(gen_random_uuid())', 'forbidden'),
      ('admin',           'authenticated', k_admin_at, 'select count(*) from public.carteira_obter(null)', 'forbidden'),
      ('admin',           'authenticated', k_admin_at, 'select count(*) from public.carteira_marcas_de(gen_random_uuid(), array[]::uuid[])', 'forbidden'),
      ('admin',           'authenticated', k_admin_at, 'select count(*) from public.carteira_marcas_de(gen_random_uuid(), array(select gen_random_uuid() from generate_series(1, 501)))', 'lote_grande'),
      ('parceiro',        'authenticated', k_parc_out, 'select count(*) from public.carteira_obter(gen_random_uuid())', 'forbidden'),
      ('crawler',         'authenticated', '{"role":"authenticated","app_metadata":{"role":"crawler"}}', 'select count(*) from public.carteira_obter(gen_random_uuid())', 'forbidden'),
      ('login sem papel', 'authenticated', k_semp, 'select count(*) from public.carteira_marcas_de(gen_random_uuid(), array[]::uuid[])', 'forbidden'),
      ('anon',            'anon',          k_anon, 'select count(*) from public.carteira_obter(gen_random_uuid())', 'negado'),
      ('anon',            'anon',          k_anon, 'select count(*) from public.carteira_marcas_de(gen_random_uuid(), array[]::uuid[])', 'negado')
    ) as t(cenario, papel, claims, chamada, esperado)
  loop
    v_got := pg_temp.t232(c.papel, c.claims, c.chamada);
    if v_got = c.esperado then
      v_ok := v_ok + 1; v_rep := v_rep || format(E'\n✔  %-15s %-80s %s', c.cenario, left(c.chamada, 80), v_got);
    else
      v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  %-15s %-80s esperado=%s obtido=%s', c.cenario, left(c.chamada, 80), c.esperado, v_got);
    end if;
  end loop;

  -- ---- FOR-233: uma carteira real (se houver) ---------------------------------------------------------
  select ct.id, ct.owner_id, coalesce(u.raw_app_meta_data ->> 'role', '') as papel_dono into v_cart
    from public.carteiras ct left join auth.users u on u.id = ct.owner_id
   where exists (select 1 from public.carteira_itens ci where ci.carteira_id = ct.id)
   order by ct.created_at nulls last, ct.id
   limit 1;
  if v_cart.id is null then
    v_rep := v_rep || E'\n·  nenhuma carteira com itens: equivalência com carteira_listar/carteira_marcas não testada';
  else
    v_dono := format('{"sub":"%s","role":"authenticated","app_metadata":{"role":"%s"}}', v_cart.owner_id, v_cart.papel_dono);
    -- incidentes da carteira (avulsos ∪ via processo), no máximo 200
    select array_agg(x.iid) into v_ids from (
      select ci.incidente_id as iid from public.carteira_itens ci where ci.carteira_id = v_cart.id and ci.tipo = 'incidente'
      union
      select i.id from public.carteira_itens ci join public.incidentes i on i.processo_id = ci.processo_id
       where ci.carteira_id = v_cart.id and ci.tipo = 'processo'
      limit 200) x;
    -- carteira_obter (admin alheio) = linha de carteira_listar(p_todas)
    v_a := pg_temp.t232('authenticated', k_admin_at,
             format('select string_agg(t::text, %L) from public.carteira_obter(%L::uuid) t', '|', v_cart.id), true);
    v_b := pg_temp.t232('authenticated', k_admin_at,
             format('select string_agg(t::text, %L) from public.carteira_listar(null, true) t where t.id = %L::uuid', '|', v_cart.id), true);
    if v_a = v_b and v_a not like 'erro%' and v_a <> '∅' then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  carteira real: carteira_obter (admin) = linha de carteira_listar(p_todas)';
    else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  carteira real: carteira_obter=%s carteira_listar=%s', v_a, v_b); end if;
    -- dono
    if v_cart.papel_dono in ('admin', 'parceiro') then
      v_got := pg_temp.t232('authenticated', v_dono, format('select count(*) from public.carteira_obter(%L::uuid)', v_cart.id), true);
      if v_got = '1' then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  carteira real: o dono obtém a carteira (1 linha)';
      else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  carteira real: dono obteve %s', v_got); end if;
    end if;
    -- parceiro alheio
    v_got := pg_temp.t232('authenticated', k_parc_out, format('select count(*) from public.carteira_obter(%L::uuid)', v_cart.id));
    if v_got = 'forbidden' then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  carteira real: parceiro alheio → forbidden em carteira_obter';
    else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  carteira real: parceiro alheio em carteira_obter → %s', v_got); end if;
    v_got := pg_temp.t232('authenticated', k_parc_out, format('select count(*) from public.carteira_marcas_de(%L::uuid, %L::uuid[])', v_cart.id, v_ids));
    if v_got = 'forbidden' then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  carteira real: parceiro alheio → forbidden em carteira_marcas_de';
    else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  carteira real: parceiro alheio em carteira_marcas_de → %s', v_got); end if;
    -- marcas: admin alheio por carteira = marcas do dono filtradas pela carteira
    if v_cart.papel_dono in ('admin', 'parceiro') then
      v_a := pg_temp.t232('authenticated', k_admin_at,
               format('select string_agg(t::text, %L order by t.incidente_id) from public.carteira_marcas_de(%L::uuid, %L::uuid[]) t', '|', v_cart.id, v_ids), true);
      v_b := pg_temp.t232('authenticated', v_dono,
               format('select string_agg(t::text, %L order by t.incidente_id) from public.carteira_marcas(%L::uuid[]) t where t.carteira_id = %L::uuid', '|', v_ids, v_cart.id), true);
      if v_a = v_b and v_a not like 'erro%' then
        v_ok := v_ok + 1;
        v_rep := v_rep || format(E'\n✔  carteira real: carteira_marcas_de (admin) = carteira_marcas do dono nessa carteira (%s incidentes)', cardinality(v_ids));
      else
        v_falhas := v_falhas + 1;
        v_rep := v_rep || format(E'\n✘  carteira real: marcas divergem: marcas_de=%s marcas_dono=%s', left(v_a, 200), left(v_b, 200));
      end if;
    end if;
  end if;

  raise exception E'FOR-232/233 TESTE: % falha(s), % ok\n%', v_falhas, v_ok, v_rep;
end
$for232_teste$;

rollback;  -- só alcançado se o DO não levantar (não deveria)
