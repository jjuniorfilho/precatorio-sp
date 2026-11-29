-- =====================================================================================================
-- FOR-226 — Teste pós-aplicação dos SQL 3 e 4 (rodar no SQL Editor DEPOIS de for220_3 e for220_4).
--
-- Um único DO que TERMINA EM RAISE EXCEPTION com o relatório (o SQL Editor só mostra o último resultado, e a
-- exceção desfaz qualquer escrita — rollback por construção). "FOR-226 TESTE: 0 falha(s)" no topo = tudo certo.
--
-- Simula cada chamador trocando o papel (set_config('role')) e os claims do JWT, como o PostgREST faz.
-- Chamadas LEVES em produção (nada varre incidentes/andamentos):
--   contar_processos_incidente(p_q => '00')            → menos de 3 dígitos vira `and false`
--   buscar_processos_incidente(p_q => '00', p_limit => 1) → idem
--   partes_passivas_mais_comuns(1)                      → lê a MV pequena
--   partes_passivas_buscar                              → só chamada pelos papéis barrados (o guard roda antes);
--                                                         para o parceiro, conferida no catálogo (o corpo lê
--                                                         todas as partes passivas)
--   carteira inexistente (uuid zero)                    → _carteira_acesso responde forbidden sem ler nada
--   carteira real (se existir): 1 linha por ctid (limit 1); contar/buscar dela resolvem por PK
--   merges                                              → só catálogo (guard da FOR-221, bloco FOR-226, ACL)
-- =====================================================================================================

begin;
set local statement_timeout = '30s';
set local lock_timeout = '2s';

do $for226_teste$
declare
  c        record;
  v_rep    text := '';
  v_falhas integer := 0;
  v_ok     integer := 0;
  v_got    text;
  v_state  text;
  v_msg    text;
  v_n      bigint;
  v_cart   uuid;
  v_owner  uuid;
  k_admin  constant text := '{"role":"authenticated","sub":"f2260000-0000-4000-8000-0000000000a1","app_metadata":{"role":"admin"}}';
  k_crawl  constant text := '{"role":"authenticated","sub":"f2260000-0000-4000-8000-0000000000c1","app_metadata":{"role":"crawler"}}';
  k_parc   constant text := '{"role":"authenticated","sub":"f2260000-0000-4000-8000-0000000000b1","app_metadata":{"role":"parceiro"}}';
  k_semp   constant text := '{"role":"authenticated","sub":"f2260000-0000-4000-8000-0000000000d1","app_metadata":{"provider":"email"}}';
  k_anon   constant text := '{"role":"anon"}';
  k_srv    constant text := '{"role":"service_role"}';
  k_dono   text;
  q_contar constant text := $$select public.contar_processos_incidente(p_q => '00')$$;
  q_buscar constant text := $$select count(*) from public.buscar_processos_incidente(p_q => '00', p_limit => 1)$$;
  q_ppmc   constant text := $$select count(*) from public.partes_passivas_mais_comuns(1)$$;
  q_ppb    constant text := $$select count(*) from public.partes_passivas_buscar('__for226_teste__', 1)$$;
  q_cart0  constant text := $$select public.contar_processos_incidente(p_carteira_id => '00000000-0000-0000-0000-000000000000')$$;
begin
  -- ---- papéis × funções -------------------------------------------------------------------------
  for c in
    select * from (values
      ('parceiro',        'authenticated', k_parc,  'contar',              q_contar, 'ok'),
      ('parceiro',        'authenticated', k_parc,  'buscar',              q_buscar, 'ok'),
      ('parceiro',        'authenticated', k_parc,  'partes_passivas_mais_comuns', q_ppmc, 'ok'),
      ('parceiro',        'authenticated', k_parc,  'carteira inexistente', q_cart0, 'forbidden'),
      ('admin',           'authenticated', k_admin, 'contar',              q_contar, 'ok'),
      ('admin',           'authenticated', k_admin, 'buscar',              q_buscar, 'ok'),
      ('admin',           'authenticated', k_admin, 'partes_passivas_mais_comuns', q_ppmc, 'ok'),
      ('admin',           'authenticated', k_admin, 'carteira inexistente', q_cart0, 'forbidden'),
      ('service_role',    'service_role',  k_srv,   'contar',              q_contar, 'ok'),
      ('crawler',         'authenticated', k_crawl, 'contar',              q_contar, 'forbidden'),
      ('crawler',         'authenticated', k_crawl, 'buscar',              q_buscar, 'forbidden'),
      ('crawler',         'authenticated', k_crawl, 'partes_passivas_mais_comuns', q_ppmc, 'forbidden'),
      ('crawler',         'authenticated', k_crawl, 'partes_passivas_buscar', q_ppb, 'forbidden'),
      ('login sem papel', 'authenticated', k_semp,  'contar',              q_contar, 'forbidden'),
      ('login sem papel', 'authenticated', k_semp,  'buscar',              q_buscar, 'forbidden'),
      ('login sem papel', 'authenticated', k_semp,  'partes_passivas_mais_comuns', q_ppmc, 'forbidden'),
      ('login sem papel', 'authenticated', k_semp,  'partes_passivas_buscar', q_ppb, 'forbidden'),
      ('anon',            'anon',          k_anon,  'contar',              q_contar, 'negado'),
      ('anon',            'anon',          k_anon,  'buscar',              q_buscar, 'negado'),
      ('anon',            'anon',          k_anon,  'partes_passivas_mais_comuns', q_ppmc, 'negado'),
      ('anon',            'anon',          k_anon,  'partes_passivas_buscar', q_ppb, 'negado')
    ) as t(cenario, papel, claims, fn, chamada, esperado)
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
                 else 'erro ' || v_state || ': ' || left(v_msg, 120)
               end;
    end;
    perform set_config('role', 'none', true);
    perform set_config('request.jwt.claims', '', true);
    if v_got = c.esperado then
      v_ok := v_ok + 1;
      v_rep := v_rep || format(E'\n✔  %-16s %-30s %s', c.cenario, c.fn, v_got);
    else
      v_falhas := v_falhas + 1;
      v_rep := v_rep || format(E'\n✘  %-16s %-30s esperado=%s obtido=%s', c.cenario, c.fn, c.esperado, v_got);
    end if;
  end loop;

  -- ---- catálogo ---------------------------------------------------------------------------------
  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.proname in ('buscar_processos_incidente', 'contar_processos_incidente',
                       'partes_passivas_mais_comuns', 'partes_passivas_buscar')
     and position('public.assert_admin_or_parceiro(); /* FOR-226 guard */' in p.prosrc) > 0
     and position('assert_admin()' in p.prosrc) = 0
     and has_function_privilege('authenticated', p.oid, 'execute')
     and not has_function_privilege('anon', p.oid, 'execute');
  if v_n = 4 then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  catálogo: 4 funções com guard admin-ou-parceiro, authenticated sim, anon não (inclui partes_passivas_buscar)';
  else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  catálogo: guard admin-ou-parceiro em %s de 4 funções', v_n); end if;

  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname in ('buscar_processos_incidente', 'contar_processos_incidente')
     and 'p_carteira_id' = any(p.proargnames);
  if v_n = 2 and (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
                    and proname in ('buscar_processos_incidente', 'contar_processos_incidente')) = 2 then
    v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  catálogo: buscar/contar com p_carteira_id e sem overload antigo';
  else v_falhas := v_falhas + 1; v_rep := v_rep || E'\n✘  catálogo: assinatura de buscar/contar inesperada (overload antigo?)'; end if;

  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname like 'merge_legado%'
     and position('perform public.assert_admin_or_crawler(); /* FOR-221 guard */' in p.prosrc) > 0
     and position('FOR-226' in p.prosrc) > 0
     and has_function_privilege('authenticated', p.oid, 'execute')
     and not has_function_privilege('anon', p.oid, 'execute');
  if v_n = 4 then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  catálogo: 4 merges com guard FOR-221 + bloco de carteira (FOR-226), ACL intacta';
  else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  catálogo: merges com guard+bloco em %s de 4', v_n); end if;

  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname in ('assert_admin_or_parceiro', '_carteira_incidente_ids')
     and not has_function_privilege('anon', p.oid, 'execute')
     and not has_function_privilege('authenticated', p.oid, 'execute');
  if v_n = 2 then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  catálogo: helpers novos sem EXECUTE para anon/authenticated';
  else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  catálogo: helpers novos fechados: %s de 2', v_n); end if;

  -- RPCs e merges leem/escrevem carteira_itens como o dono das funções: ele precisa passar pela RLS (dono da
  -- tabela sem FORCE ROW LEVEL SECURITY, ou papel com BYPASSRLS)
  select count(*) into v_n
    from pg_class t join pg_roles r on r.oid = t.relowner
   where t.oid in ('public.carteiras'::regclass, 'public.carteira_itens'::regclass)
     and t.relowner = (select proowner from pg_proc where oid = 'public._carteira_incidente_ids(uuid)'::regprocedure)
     and (r.rolbypassrls or not t.relforcerowsecurity);
  if v_n = 2 then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  catálogo: carteiras/carteira_itens com o mesmo dono das funções e sem FORCE RLS';
  else v_falhas := v_falhas + 1; v_rep := v_rep || E'\n✘  catálogo: dono/RLS de carteiras/carteira_itens impede as funções'; end if;

  -- ---- carteira real (se houver) ------------------------------------------------------------------
  -- a carteira com mais itens (tabela pequena; exercita processo inteiro + avulsos quando houver)
  select ca.id, ca.owner_id into v_cart, v_owner
    from public.carteiras ca
   order by (select count(*) from public.carteira_itens ci where ci.carteira_id = ca.id) desc
   limit 1;
  if v_cart is null then
    v_rep := v_rep || E'\n·  nenhuma carteira em produção ainda: casos de conteúdo (dono/alheio/admin numa carteira real) pulados';
  else
    k_dono := format('{"role":"authenticated","sub":"%s","app_metadata":{"role":"parceiro"}}', v_owner);
    for c in
      select * from (values
        ('dono (como parceiro)', k_dono,  'ok'),
        ('parceiro alheio',      k_parc,  'forbidden'),
        ('admin',                k_admin, 'ok')
      ) as t(cenario, claims, esperado)
    loop
      begin
        perform set_config('request.jwt.claims', c.claims, true);
        perform set_config('role', 'authenticated', true);
        execute format('select public.contar_processos_incidente(p_carteira_id => %L)', v_cart) into v_n;
        execute format('select count(*) from public.buscar_processos_incidente(p_carteira_id => %L, p_limit => 1)', v_cart);
        v_got := 'ok';
        perform set_config('role', 'none', true);
      exception when others then
        get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
        v_got := case when v_state = '42501' and v_msg = 'forbidden' then 'forbidden'
                      else 'erro ' || v_state || ': ' || left(v_msg, 120) end;
      end;
      perform set_config('role', 'none', true);
      perform set_config('request.jwt.claims', '', true);
      if v_got = c.esperado then
        v_ok := v_ok + 1;
        v_rep := v_rep || format(E'\n✔  carteira %s… %-22s %s%s', left(v_cart::text, 8), c.cenario, v_got,
                                 case when v_got = 'ok' then format(' (contar = %s)', v_n) else '' end);
      else
        v_falhas := v_falhas + 1;
        v_rep := v_rep || format(E'\n✘  carteira %s… %-22s esperado=%s obtido=%s', left(v_cart::text, 8), c.cenario, c.esperado, v_got);
      end if;
    end loop;
  end if;

  raise exception E'FOR-226 TESTE: % falha(s), % ok\n%', v_falhas, v_ok, v_rep;
end
$for226_teste$;

rollback;  -- só alcançado se o DO não levantar (não deveria)
