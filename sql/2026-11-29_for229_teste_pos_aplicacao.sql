-- =====================================================================================================
-- FOR-229 — Teste pós-aplicação (rodar no SQL Editor DEPOIS dos SQL 1 e 2; de novo depois do 2b).
--
-- Um único DO que TERMINA EM RAISE EXCEPTION com o relatório (o SQL Editor só mostra o último resultado, e a
-- exceção desfaz qualquer escrita — rollback por construção). Leia a mensagem de erro: é o relatório.
--   "FOR-229 TESTE: 0 falha(s)" no topo = tudo certo.
--
-- Leve: catálogo + chamadas que não varrem tabela grande (carteira_marcas com lista vazia, resumo de 26 linhas,
-- SELECT ... LIMIT 0 nos objetos fechados, que o Postgres barra no privilégio antes de ler).
-- Simula cada chamador trocando o papel e os claims do JWT, como o PostgREST faz.
-- =====================================================================================================

begin;
set local statement_timeout = '30s';
set local lock_timeout = '2s';

do $for229_teste$
declare
  c        record;
  v_rep    text := '';
  v_falhas integer := 0;
  v_falhas_antes integer;
  v_ok     integer := 0;
  v_got    text;
  v_state  text;
  v_msg    text;
  v_2b     boolean;
  k_admin  constant text := '{"sub":"00000000-0000-0000-0000-00000000a229","role":"authenticated","app_metadata":{"role":"admin"}}';
  k_crawl  constant text := '{"sub":"00000000-0000-0000-0000-00000000c229","role":"authenticated","app_metadata":{"role":"crawler"}}';
  k_parc   constant text := '{"sub":"00000000-0000-0000-0000-00000000b229","role":"authenticated","app_metadata":{"role":"parceiro"}}';
  k_semp   constant text := '{"sub":"00000000-0000-0000-0000-00000000d229","role":"authenticated","app_metadata":{"provider":"email"}}';
  k_anon   constant text := '{"role":"anon"}';
  k_srv    constant text := '{"role":"service_role"}';
begin
  v_2b := not has_table_privilege('authenticated', 'public.mv_resumo_descobertas', 'select');

  -- Leitores que dependem do privilégio de quem chama: função SECURITY INVOKER executável por authenticated que cita
  -- um objeto fechado quebraria com 42501 (os leitores esperados são security definer ou crons como postgres)
  for c in
    select p.oid::regprocedure::text as fn
      from pg_proc p
     where p.pronamespace = 'public'::regnamespace and not p.prosecdef
       and has_function_privilege('authenticated', p.oid, 'execute')
       and p.prosrc ~ '(mv_processos_agrupado|mv_advogado_carteira|mv_resumo_descobertas|backfill_numero_depre_estado|backfill_valor_depre_estado)'
  loop
    v_falhas := v_falhas + 1;
    v_rep := v_rep || format(E'\n✘  %s é security invoker, executável por authenticated e lê um objeto fechado', c.fn);
  end loop;
  for c in
    select distinct v.oid::regclass::text as obj
      from pg_depend d
      join pg_rewrite rw on rw.oid = d.objid
      join pg_class v on v.oid = rw.ev_class
     where d.classid = 'pg_rewrite'::regclass and v.relkind = 'v'
       and d.refobjid in (select oid from pg_class where relnamespace = 'public'::regnamespace
                            and relname in ('mv_processos_agrupado', 'mv_advogado_carteira', 'mv_resumo_descobertas',
                                            'backfill_numero_depre_estado', 'backfill_valor_depre_estado'))
       and has_table_privilege('authenticated', v.oid, 'select')
  loop
    v_falhas := v_falhas + 1;
    v_rep := v_rep || format(E'\n✘  view %s lê um objeto fechado e é legível por authenticated', c.obj);
  end loop;
  if to_regclass('cron.job') is not null then
    execute $q$select string_agg(jobid::text, ',') from cron.job
                where username <> 'postgres'
                  and command ~ '(mv_processos_agrupado|mv_advogado_carteira|mv_resumo_descobertas|backfill_numero_depre_estado|backfill_valor_depre_estado)'$q$
      into v_msg;
    if v_msg is not null then
      v_falhas := v_falhas + 1;
      v_rep := v_rep || format(E'\n✘  pg_cron: jobs %s citam objeto fechado e não rodam como postgres', v_msg);
    end if;
  end if;
  v_rep := v_rep || E'\n·  leitores dos objetos fechados conferidos no catálogo (funções invoker, views, pg_cron)';

  -- ---- catálogo ------------------------------------------------------------------------------------
  for c in select * from (values
      ('carteira_marcas devolve adicionado_em',
       pg_get_function_result('public.carteira_marcas(uuid[])'::regprocedure)
         = 'TABLE(incidente_id uuid, carteira_id uuid, nome text, tipo text, adicionado_em timestamp with time zone)'),
      ('carteira_marcas: anon sem EXECUTE, authenticated com',
       not has_function_privilege('anon', 'public.carteira_marcas(uuid[])', 'execute')
       and has_function_privilege('authenticated', 'public.carteira_marcas(uuid[])', 'execute')),
      ('carteira_mover_item grava created_at = now() ao mover',
       position('set carteira_id = p_destino, created_at = now()' in
                (select prosrc from pg_proc where oid = 'public.carteira_mover_item(uuid,uuid)'::regprocedure)) > 0),
      ('resumo_descobertas_mv: guard na 1ª linha',
       position('perform public.assert_admin(); /* FOR-221 guard */' in
                coalesce((select prosrc from pg_proc where oid = to_regprocedure('public.resumo_descobertas_mv()')), '')) > 0),
      ('resumo_descobertas_mv: classe admin na FOR-221',
       exists (select 1 from for221_backup.classificacao where nome = 'resumo_descobertas_mv' and classe = 'admin')),
      ('resumo_descobertas_mv: anon sem EXECUTE',
       to_regprocedure('public.resumo_descobertas_mv()') is not null
       and not has_function_privilege('anon', 'public.resumo_descobertas_mv()', 'execute')),
      ('sequências de public: anon sem nada e authenticated sem UPDATE',
       not exists (select 1 from pg_class s
                    where s.relnamespace = 'public'::regnamespace and s.relkind = 'S'
                      and (has_sequence_privilege('anon', s.oid, 'select,usage,update')
                           or has_sequence_privilege('authenticated', s.oid, 'update')))),
      ('sequências djen_*: authenticated com USAGE (insert do worker com login crawler)',
       not exists (select 1 from pg_class s
                    where s.relnamespace = 'public'::regnamespace and s.relkind = 'S'
                      and s.relname in ('djen_advogados_id_seq', 'djen_depre_id_seq', 'djen_link_diag_id_seq')
                      and not has_sequence_privilege('authenticated', s.oid, 'usage')))
    ) as t(nome, passou)
  loop
    if c.passou then
      v_ok := v_ok + 1; v_rep := v_rep || format(E'\n✔  %s', c.nome);
    else
      v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  %s', c.nome);
    end if;
  end loop;

  v_falhas_antes := v_falhas;
  -- Varredura: MV, view sem security_invoker, tabela sem RLS em public com qualquer leitura para anon/authenticated
  for c in
    select cl.relname::text as obj, cl.oid as relid, cl.relkind
      from pg_class cl
     where cl.relnamespace = 'public'::regnamespace
       and (cl.relkind = 'm'
            or (cl.relkind = 'v' and not exists (select 1 from unnest(coalesce(cl.reloptions, '{}')) o
                                                  where lower(o) in ('security_invoker=true', 'security_invoker=on',
                                                                     'security_invoker=1', 'security_invoker=yes')))
            or (cl.relkind in ('r', 'p') and not cl.relrowsecurity))
       and (has_table_privilege('anon', cl.oid, 'select') or has_table_privilege('authenticated', cl.oid, 'select'))
     order by 1
  loop
    if c.obj = 'mv_resumo_descobertas' and not has_table_privilege('anon', c.relid, 'select') then
      v_rep := v_rep || E'\n·  mv_resumo_descobertas ainda legível por authenticated: SQL 2b pendente (aplicar depois do deploy do frontend)';
    else
      v_falhas := v_falhas + 1;
      v_rep := v_rep || format(E'\n✘  %s (relkind %s) sem RLS e legível por anon/authenticated', c.obj, c.relkind);
    end if;
  end loop;
  if v_falhas = v_falhas_antes then
    v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  varredura: nenhuma MV, view sem security_invoker ou tabela sem RLS em public legível por anon/authenticated';
  end if;

  -- PG 17+: MAINTAIN (refresh/vacuum) também não pode sobrar para anon/authenticated nos objetos fechados
  if current_setting('server_version_num')::int >= 170000 then
    for c in
      select cl.relname::text as obj
        from pg_class cl
       where cl.relnamespace = 'public'::regnamespace
         and cl.relname in ('mv_processos_agrupado', 'mv_advogado_carteira', 'mv_resumo_descobertas',
                            'backfill_numero_depre_estado', 'backfill_valor_depre_estado')
         and exists (select 1 from aclexplode(cl.relacl) a
                      where a.grantee in ('anon'::regrole, 'authenticated'::regrole) and a.privilege_type <> 'SELECT')
    loop
      v_falhas := v_falhas + 1;
      v_rep := v_rep || format(E'\n✘  %s: anon/authenticated com privilégio além de SELECT', c.obj);
    end loop;
  end if;

  -- ---- chamadas por papel --------------------------------------------------------------------------
  for c in
    select * from (values
      ('parceiro',        'authenticated', k_parc,  'select count(*) from public.carteira_marcas(array[]::uuid[])', 'ok'),
      ('admin',           'authenticated', k_admin, 'select count(*) from public.carteira_marcas(array[]::uuid[])', 'ok'),
      ('crawler',         'authenticated', k_crawl, 'select count(*) from public.carteira_marcas(array[]::uuid[])', 'forbidden'),
      ('anon',            'anon',          k_anon,  'select count(*) from public.carteira_marcas(array[]::uuid[])', 'negado'),
      ('admin',           'authenticated', k_admin, 'select count(*) from public.resumo_descobertas_mv()', 'ok'),
      ('service_role',    'service_role',  k_srv,   'select count(*) from public.resumo_descobertas_mv()', 'ok'),
      ('parceiro',        'authenticated', k_parc,  'select count(*) from public.resumo_descobertas_mv()', 'forbidden'),
      ('login sem papel', 'authenticated', k_semp,  'select count(*) from public.resumo_descobertas_mv()', 'forbidden'),
      ('crawler',         'authenticated', k_crawl, 'select count(*) from public.resumo_descobertas_mv()', 'forbidden'),
      ('anon',            'anon',          k_anon,  'select count(*) from public.resumo_descobertas_mv()', 'negado'),
      ('parceiro',        'authenticated', k_parc,  'select 1 from public.mv_processos_agrupado limit 0', 'negado'),
      ('parceiro',        'authenticated', k_parc,  'select 1 from public.mv_advogado_carteira limit 0', 'negado'),
      ('parceiro',        'authenticated', k_parc,  'select 1 from public.backfill_numero_depre_estado limit 0', 'negado'),
      ('parceiro',        'authenticated', k_parc,  'select 1 from public.backfill_valor_depre_estado limit 0', 'negado'),
      ('parceiro',        'authenticated', k_parc,  'select 1 from public.mv_partes_passivas_mais_comuns limit 0', 'negado'),
      ('parceiro',        'authenticated', k_parc,  'select 1 from public.mv_resumo_descobertas limit 0', case when v_2b then 'negado' else 'ok' end),
      ('login sem papel', 'authenticated', k_semp,  'select 1 from public.mv_processos_agrupado limit 0', 'negado'),
      ('login sem papel', 'authenticated', k_semp,  'select 1 from public.mv_advogado_carteira limit 0', 'negado'),
      ('login sem papel', 'authenticated', k_semp,  'select 1 from public.backfill_numero_depre_estado limit 0', 'negado'),
      ('login sem papel', 'authenticated', k_semp,  'select 1 from public.mv_resumo_descobertas limit 0', case when v_2b then 'negado' else 'ok' end),
      ('admin',           'authenticated', k_admin, 'select 1 from public.mv_resumo_descobertas limit 0', case when v_2b then 'negado' else 'ok' end),
      ('anon',            'anon',          k_anon,  'select 1 from public.mv_resumo_descobertas limit 0', 'negado'),
      ('anon',            'anon',          k_anon,  'select 1 from public.mv_processos_agrupado limit 0', 'negado'),
      ('service_role',    'service_role',  k_srv,   'select 1 from public.mv_processos_agrupado limit 0', 'ok'),
      ('service_role',    'service_role',  k_srv,   'select 1 from public.backfill_valor_depre_estado limit 0', 'ok')
    ) as t(cenario, papel, claims, chamada, esperado)
  loop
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
                 when v_state = '42P01'                                     then 'ausente'
                 else 'erro ' || v_state || ': ' || left(v_msg, 120)
               end;
    end;
    perform set_config('role', 'none', true);
    perform set_config('request.jwt.claims', '', true);

    if v_got = c.esperado or (v_got = 'ausente' and c.chamada like '%mv_partes_passivas%') then
      v_ok := v_ok + 1;
      v_rep := v_rep || format(E'\n✔  %-16s %-72s %s', c.cenario, c.chamada, v_got);
    else
      v_falhas := v_falhas + 1;
      v_rep := v_rep || format(E'\n✘  %-16s %-72s esperado=%s obtido=%s', c.cenario, c.chamada, c.esperado, v_got);
    end if;
  end loop;

  v_rep := v_rep || case when v_2b then E'\n·  SQL 2b aplicado' else E'\n·  SQL 2b ainda NÃO aplicado' end;
  raise exception E'FOR-229 TESTE: % falha(s), % ok\n%', v_falhas, v_ok, v_rep;
end
$for229_teste$;

rollback;  -- só alcançado se o DO não levantar (não deveria)
