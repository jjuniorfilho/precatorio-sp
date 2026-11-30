-- =====================================================================================================
-- FOR-235 — Teste pós-aplicação (rodar no SQL Editor DEPOIS de sql/2026-11-30_for235_carteira_painel_incidente.sql).
--
-- Um único DO que TERMINA EM RAISE EXCEPTION com o relatório (o SQL Editor só mostra o último resultado, e a
-- exceção desfaz qualquer escrita — inclusive o consumo de teste do "Enriquecer precatório" e o usuário simulado).
--   "FOR-235 TESTE: 0 falha(s)" no topo = tudo certo.
-- Simula cada chamador trocando o papel (set_config('role')) e os claims do JWT, como o PostgREST faz.
-- Nada varre tabela grande: usa UMA carteira real com itens (se houver) e um incidente dela.
-- Cria uma função auxiliar em pg_temp (desfeita junto com tudo).
-- =====================================================================================================

begin;
set local statement_timeout = '60s';
set local lock_timeout = '2s';

create function pg_temp.t235(p_papel text, p_claims text, p_sql text, p_valor boolean default false)
returns text
language plpgsql
as $t235$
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
           when s = '42501' and m like 'permission denied%' then 'negado'
           when s = '42501' and m = 'forbidden'             then 'forbidden'
           when m = 'limite_enriquecer'                     then 'limite_enriquecer'
           when m = 'enriquecer_aguarde'                    then 'enriquecer_aguarde'
           when m = 'processo_depre_invalido'               then 'depre_invalido'
           else 'erro ' || s || ': ' || left(m, 120)
         end;
end
$t235$;

do $for235_teste$
declare
  k_fake    constant uuid := '00000000-0000-0000-0000-00000000f235';
  k_outro   constant uuid := '00000000-0000-0000-0000-00000000f236';   -- parceiro sem carteira nenhuma
  k_admin   constant text := '{"sub":"00000000-0000-0000-0000-00000000a235","role":"authenticated","app_metadata":{"role":"admin"}}';
  k_semp    constant text := '{"sub":"00000000-0000-0000-0000-00000000d235","role":"authenticated","app_metadata":{"provider":"email"}}';
  k_crawl   constant text := '{"sub":"00000000-0000-0000-0000-00000000e235","role":"authenticated","app_metadata":{"role":"crawler"}}';
  k_anon    constant text := '{"role":"anon"}';
  k_rpcs    constant text[] := array[
    'select public.carteira_incidente_detalhe(gen_random_uuid(), gen_random_uuid())::text',
    'select public.carteira_consultas_pagamento(gen_random_uuid(), ''0000000-00.2020.8.26.0500'', 5)::text',
    'select (select count(*) from public.enriquecer_saldo())::text',
    'select public.enriquecer_reservar(''0000000-00.2020.8.26.0500'', gen_random_uuid())::text'];
  k_parc_out text := format('{"sub":"%s","role":"authenticated","app_metadata":{"role":"parceiro"}}', k_outro);
  c         record;
  v_rep     text := '';
  v_falhas  integer := 0;
  v_ok      integer := 0;
  v_got     text;
  v_sql     text;
  v_uid     uuid;
  v_cart    record;
  v_inc     uuid;
  v_depre   text;
  v_dono    text;
  v_a       text;
  v_b       text;
begin
  -- ---- catálogo ------------------------------------------------------------------------------------
  for c in select * from (values
      ('4 RPCs de login: security definer, search_path=public, guard _carteira_guard antes de tudo',
       (select count(*) from pg_proc p where p.pronamespace = 'public'::regnamespace
          and p.proname in ('carteira_incidente_detalhe', 'carteira_consultas_pagamento', 'enriquecer_saldo', 'enriquecer_reservar')
          and p.prosecdef and p.proconfig = '{search_path=public}'
          and position('perform public._carteira_guard();' in p.prosrc) > 0) = 4),
      ('4 RPCs de login: authenticated e service_role executam, anon/PUBLIC não',
       (select count(*) from pg_proc p where p.pronamespace = 'public'::regnamespace
          and p.proname in ('carteira_incidente_detalhe', 'carteira_consultas_pagamento', 'enriquecer_saldo', 'enriquecer_reservar')
          and has_function_privilege('authenticated', p.oid, 'execute')
          and has_function_privilege('service_role', p.oid, 'execute')
          and not has_function_privilege('anon', p.oid, 'execute')
          and not exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0)) = 4),
      ('enriquecer_estornar e helpers: só service_role',
       (select count(*) from pg_proc p where p.pronamespace = 'public'::regnamespace
          and p.proname in ('enriquecer_estornar', '_carteira_tem_incidente', '_carteira_tem_depre', '_enriquecer_limite',
                            '_enriquecer_usados_mes', '_depre_canonico', '_enriquecer_max_por_minuto')
          and p.prosecdef
          and has_function_privilege('service_role', p.oid, 'execute')
          and not has_function_privilege('authenticated', p.oid, 'execute')
          and not has_function_privilege('anon', p.oid, 'execute')) = 7),
      ('enriquecer_consumo: RLS ligada, nenhum privilégio para anon/authenticated',
       (select relrowsecurity from pg_class where oid = to_regclass('public.enriquecer_consumo'))
       and not has_table_privilege('anon', 'public.enriquecer_consumo', 'select')
       and not has_table_privilege('authenticated', 'public.enriquecer_consumo', 'select')
       and not has_table_privilege('authenticated', 'public.enriquecer_consumo', 'insert')
       and not has_table_privilege('authenticated', 'public.enriquecer_consumo', 'update')),
      ('usuarios_limites.max_enriquecer_mes: integer, default 1000, check >= 0',
       exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'usuarios_limites'
                 and column_name = 'max_enriquecer_mes' and data_type = 'integer' and column_default = '1000')
       and exists (select 1 from pg_constraint where conname = 'usuarios_limites_max_enriquecer_mes_check')),
      ('classificação FOR-221: 4 admin_ou_parceiro + 7 fechada',
       (select count(*) from for221_backup.classificacao
         where (nome in ('carteira_incidente_detalhe', 'carteira_consultas_pagamento', 'enriquecer_saldo', 'enriquecer_reservar')
                and classe = 'admin_ou_parceiro')
            or (nome in ('enriquecer_estornar', '_carteira_tem_incidente', '_carteira_tem_depre', '_enriquecer_limite',
                         '_enriquecer_usados_mes', '_depre_canonico', '_enriquecer_max_por_minuto')
                and classe = 'fechada')) = 11)
    ) as t(nome, passou)
  loop
    if coalesce(c.passou, false) then v_ok := v_ok + 1; v_rep := v_rep || format(E'\n✔  %s', c.nome);
    else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  %s', c.nome); end if;
  end loop;

  -- ---- papéis sem acesso -----------------------------------------------------------------------------
  foreach v_sql in array k_rpcs loop
    for c in select * from (values
        ('anon',            'anon',          k_anon,     'negado'),
        ('login sem papel', 'authenticated', k_semp,     'forbidden'),
        ('crawler',         'authenticated', k_crawl,    'forbidden')
      ) as t(cenario, papel, claims, esperado)
    loop
      v_got := pg_temp.t235(c.papel, c.claims, v_sql);
      if v_got = c.esperado then v_ok := v_ok + 1;
      else v_falhas := v_falhas + 1;
           v_rep := v_rep || format(E'\n✘  %-15s %-60s esperado=%s obtido=%s', c.cenario, left(v_sql, 60), c.esperado, v_got); end if;
    end loop;
  end loop;
  v_rep := v_rep || E'\n·  anon/login sem papel/crawler nas 4 RPCs conferidos';

  for c in select * from (values
      ('parceiro alheio: detalhe de carteira inexistente', 'authenticated', k_parc_out,
       'select public.carteira_incidente_detalhe(gen_random_uuid(), gen_random_uuid())::text', 'forbidden'),
      ('parceiro: reservar sem carteira', 'authenticated', k_parc_out,
       'select public.enriquecer_reservar(''0000000-00.2020.8.26.0500'', null)::text', 'forbidden'),
      ('admin: reservar com DEPRE inválido', 'authenticated', k_admin,
       'select public.enriquecer_reservar(''123'', null)::text', 'depre_invalido'),
      ('admin: reservar sem carteira não consome', 'authenticated', k_admin,
       'select public.enriquecer_reservar(''0000000-00.2020.8.26.0500'', null)::text',
       '{"limite": null, "usados": 0, "consumo_id": null}'),
      ('admin: saldo ilimitado', 'authenticated', k_admin,
       'select (select limite::text || ''/'' || usados from public.enriquecer_saldo())', '∅'),
      ('parceiro sem linha de limite: 1000/0', 'authenticated', k_parc_out,
       'select (select limite || ''/'' || usados from public.enriquecer_saldo())', '1000/0'),
      ('authenticated não estorna', 'authenticated', k_parc_out,
       'select public.enriquecer_estornar(gen_random_uuid())::text', 'negado'),
      ('authenticated não lê enriquecer_consumo', 'authenticated', k_parc_out,
       'select count(*)::text from public.enriquecer_consumo', 'negado')
    ) as t(cenario, papel, claims, chamada, esperado)
  loop
    v_got := pg_temp.t235(c.papel, c.claims, c.chamada,
                          c.esperado not in ('forbidden', 'negado', 'depre_invalido', 'limite_enriquecer'));
    if v_got = c.esperado then v_ok := v_ok + 1; v_rep := v_rep || format(E'\n✔  %-45s %s', c.cenario, v_got);
    else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  %-45s esperado=%s obtido=%s', c.cenario, c.esperado, v_got); end if;
  end loop;

  -- ---- conta desativada (sub-bloco desfeito) -----------------------------------------------------------
  begin
    begin
      insert into auth.users (id, email, banned_until) values (k_fake, '__for235_teste__@invalid.local', now() + interval '1 hour');
      v_uid := k_fake;
    exception when others then
      select u.id into v_uid from auth.users u
       where coalesce(u.raw_app_meta_data ->> 'role', '') <> 'crawler' and (u.banned_until is null or u.banned_until <= now())
       order by (coalesce(u.raw_app_meta_data ->> 'role', '') = 'admin'), u.id limit 1;
      if v_uid is not null then update auth.users set banned_until = now() + interval '1 hour' where id = v_uid; end if;
    end;
    if v_uid is null then
      v_falhas := v_falhas + 1; v_rep := v_rep || E'\n✘  não foi possível simular conta desativada';
    else
      foreach v_sql in array k_rpcs loop
        foreach v_a in array array['admin', 'parceiro'] loop
          v_got := pg_temp.t235('authenticated',
                     format('{"sub":"%s","role":"authenticated","app_metadata":{"role":"%s"}}', v_uid, v_a), v_sql);
          if v_got = 'forbidden' then v_ok := v_ok + 1;
          else v_falhas := v_falhas + 1;
               v_rep := v_rep || format(E'\n✘  desativada %-8s %-55s obtido %s', v_a, left(v_sql, 55), v_got); end if;
        end loop;
      end loop;
      v_rep := v_rep || E'\n·  conta desativada: as 4 RPCs → forbidden (admin e parceiro)';
    end if;
    raise exception using errcode = 'P0001', message = '__for235_volta__';
  exception when others then
    if sqlerrm <> '__for235_volta__' then
      v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  erro inesperado na simulação: %s', sqlerrm);
    end if;
  end;
  perform set_config('role', 'none', true);
  perform set_config('request.jwt.claims', '', true);

  -- ---- uma carteira real (se houver) -----------------------------------------------------------------
  select ct.id, ct.owner_id, coalesce(u.raw_app_meta_data ->> 'role', '') as papel_dono into v_cart
    from public.carteiras ct left join auth.users u on u.id = ct.owner_id
   where exists (select 1 from public.carteira_itens ci where ci.carteira_id = ct.id)
   order by (coalesce(u.raw_app_meta_data ->> 'role', '') = 'parceiro') desc, ct.created_at nulls last, ct.id limit 1;
  if v_cart.id is null then
    v_rep := v_rep || E'\n·  nenhuma carteira com itens: cenários com dado real não testados';
  else
    -- um incidente da carteira, de preferência com DEPRE
    select x.iid, i.numero_depre into v_inc, v_depre
      from (select ci.incidente_id as iid from public.carteira_itens ci where ci.carteira_id = v_cart.id and ci.tipo = 'incidente'
            union all
            select i2.id from public.carteira_itens ci join public.incidentes i2 on i2.processo_id = ci.processo_id
             where ci.carteira_id = v_cart.id and ci.tipo = 'processo'
            limit 200) x
      join public.incidentes i on i.id = x.iid
     order by (i.numero_depre is null), i.id limit 1;
    v_dono := format('{"sub":"%s","role":"authenticated","app_metadata":{"role":"%s"}}', v_cart.owner_id, v_cart.papel_dono);
    v_rep := v_rep || format(E'\n·  carteira real usada: dono com papel "%s"', v_cart.papel_dono);

    -- negativos sobre a carteira REAL (carteira inexistente daria 'forbidden' mesmo sem guard): mesmo sub do dono
    -- sem papel / como crawler → forbidden
    foreach v_sql in array array[
        format('select public.carteira_incidente_detalhe(%L::uuid, %L::uuid)::text', v_cart.id, v_inc),
        format('select public.carteira_consultas_pagamento(%L::uuid, %L, 5)::text', v_cart.id, coalesce(v_depre, '0000000-00.2020.8.26.0500')),
        format('select public.enriquecer_reservar(%L, %L::uuid)::text', coalesce(v_depre, '0000000-00.2020.8.26.0500'), v_cart.id)] loop
      foreach v_a in array array[
          format('{"sub":"%s","role":"authenticated","app_metadata":{"provider":"email"}}', v_cart.owner_id),
          format('{"sub":"%s","role":"authenticated","app_metadata":{"role":"crawler"}}', v_cart.owner_id)] loop
        v_got := pg_temp.t235('authenticated', v_a, v_sql);
        if v_got = 'forbidden' then v_ok := v_ok + 1;
        else v_falhas := v_falhas + 1;
             v_rep := v_rep || format(E'\n✘  carteira real: sub do dono sem papel/crawler %-50s → %s', left(v_sql, 50), v_got); end if;
      end loop;
    end loop;
    v_rep := v_rep || E'\n·  carteira real: sub do dono sem papel e como crawler → forbidden nas 3 RPCs';

    -- dono DESATIVADO (sub-bloco desfeito na hora) → forbidden; controle: ativo abre (logo abaixo)
    if v_cart.papel_dono in ('admin', 'parceiro') then
      begin
        update auth.users set banned_until = now() + interval '1 hour' where id = v_cart.owner_id;
        foreach v_sql in array array[
            format('select public.carteira_incidente_detalhe(%L::uuid, %L::uuid)::text', v_cart.id, v_inc),
            format('select (select count(*) from public.enriquecer_saldo())::text')] loop
          v_got := pg_temp.t235('authenticated', v_dono, v_sql);
          if v_got = 'forbidden' then v_ok := v_ok + 1;
          else v_falhas := v_falhas + 1;
               v_rep := v_rep || format(E'\n✘  carteira real: dono desativado %-50s → %s', left(v_sql, 50), v_got); end if;
        end loop;
        raise exception using errcode = 'P0001', message = '__for235_volta2__';
      exception when others then
        if sqlerrm <> '__for235_volta2__' then
          v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  erro na simulação do dono desativado: %s', sqlerrm);
        end if;
      end;
      perform set_config('role', 'none', true);
      perform set_config('request.jwt.claims', '', true);
      v_rep := v_rep || E'\n·  carteira real: dono desativado → forbidden (detalhe e saldo)';
    else
      v_rep := v_rep || E'\n·  dono da carteira real não é admin nem parceiro: dono desativado / dono × admin não testados';
    end if;

    v_a := pg_temp.t235('authenticated', k_admin,
             format('select jsonb_build_array((d->''incidente''->>''id''), (select array_agg(k order by k) from jsonb_object_keys(d) k))::text from public.carteira_incidente_detalhe(%L::uuid, %L::uuid) d', v_cart.id, v_inc), true);
    if v_a = format('["%s", ["andamentos", "campos", "depre", "incidente", "partes"]]', v_inc) then
      v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  carteira real: admin abre o incidente (5 chaves, id certo)';
    else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  carteira real: admin detalhe → %s', left(v_a, 200)); end if;

    if v_cart.papel_dono in ('admin', 'parceiro') then
      v_b := pg_temp.t235('authenticated', v_dono,
               format('select md5(public.carteira_incidente_detalhe(%L::uuid, %L::uuid)::text)', v_cart.id, v_inc), true);
      v_a := pg_temp.t235('authenticated', k_admin,
               format('select md5(public.carteira_incidente_detalhe(%L::uuid, %L::uuid)::text)', v_cart.id, v_inc), true);
      if v_a = v_b and v_a !~ '^(erro|forbidden|negado)' then
        v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  carteira real: o dono recebe o mesmo detalhe que o admin';
      else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  carteira real: dono=%s admin=%s', v_b, v_a); end if;
    end if;

    v_got := pg_temp.t235('authenticated', k_parc_out,
               format('select public.carteira_incidente_detalhe(%L::uuid, %L::uuid)::text', v_cart.id, v_inc));
    if v_got = 'forbidden' then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  carteira real: parceiro alheio → forbidden';
    else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  carteira real: parceiro alheio → %s', v_got); end if;

    v_got := pg_temp.t235('authenticated', k_admin,
               format('select public.carteira_incidente_detalhe(%L::uuid, gen_random_uuid())::text', v_cart.id));
    if v_got = 'forbidden' then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  carteira real: incidente fora da carteira → forbidden';
    else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  carteira real: incidente fora → %s', v_got); end if;

    if v_depre is not null then
      v_got := pg_temp.t235('authenticated', k_admin,
                 format('select jsonb_typeof(public.carteira_consultas_pagamento(%L::uuid, %L, 5))', v_cart.id, v_depre), true);
      if v_got = 'array' then v_ok := v_ok + 1; v_rep := v_rep || E'\n✔  carteira real: consultas TJSP do DEPRE da carteira (array)';
      else v_falhas := v_falhas + 1; v_rep := v_rep || format(E'\n✘  carteira real: consultas → %s', v_got); end if;

      if v_cart.papel_dono = 'parceiro' then
        -- consome 1 (desfeito pelo RAISE final): usados sobe 1 e o saldo bate
        v_a := pg_temp.t235('authenticated', v_dono, 'select (select usados::text from public.enriquecer_saldo())', true);
        v_got := pg_temp.t235('authenticated', v_dono,
                   format('select (public.enriquecer_reservar(%L, %L::uuid)->>''usados'')', v_depre, v_cart.id), true);
        v_b := pg_temp.t235('authenticated', v_dono, 'select (select usados::text from public.enriquecer_saldo())', true);
        if v_a ~ '^\d+$' and (v_got in ('limite_enriquecer', 'enriquecer_aguarde') or (v_got = (v_a::int + 1)::text and v_b = v_got)) then
          v_ok := v_ok + 1;
          v_rep := v_rep || format(E'\n✔  carteira real: parceiro dono reserva (usados %s → %s; desfeito)', v_a, v_got);
        else v_falhas := v_falhas + 1;
             v_rep := v_rep || format(E'\n✘  carteira real: reserva do dono antes=%s reserva=%s depois=%s', v_a, v_got, v_b); end if;
      else
        v_rep := v_rep || E'\n·  dono da carteira real não é parceiro: reserva real do parceiro não testada';
      end if;
    else
      v_rep := v_rep || E'\n·  incidente escolhido sem DEPRE: consultas/reserva com dado real não testadas';
    end if;
  end if;

  raise exception E'FOR-235 TESTE: % falha(s), % ok\n%', v_falhas, v_ok, v_rep;
end
$for235_teste$;

rollback;  -- só alcançado se o DO não levantar (não deveria)
