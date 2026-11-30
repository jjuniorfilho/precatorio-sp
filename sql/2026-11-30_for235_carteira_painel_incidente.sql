-- =====================================================================================================
-- FOR-235 (FOR-220 · Módulo Carteira) — painel do incidente na carteira + limite "Enriquecer precatório"
-- =====================================================================================================
-- Por quê
--   Na carteira (/admin/carteiras/$id) o clique numa linha passa a abrir um painel lateral com o card completo do
--   incidente (o mesmo de /admin/processos/$id), para admin e parceiro. O parceiro também pode reconsultar o valor
--   pago no portal do TJSP, com limite mensal por login ("Enriquecer precatório", padrão 1000/mês, o admin altera em
--   /admin/usuarios). O admin não tem limite.
--
-- O QUE FAZ (uma transação; idempotente):
--   1. Pré-requisitos (FOR-222/226/229/232/233 em produção).
--   2. usuarios_limites.max_enriquecer_mes (default 1000; null = ilimitado) e a tabela enriquecer_consumo.
--   3. Helpers internos (sem EXECUTE para login): _depre_canonico, _carteira_tem_incidente, _carteira_tem_depre,
--      _enriquecer_max_por_minuto, _enriquecer_limite, _enriquecer_usados_mes.
--   4. RPCs de login (guard _carteira_guard na 1ª linha + _carteira_acesso):
--        carteira_incidente_detalhe(p_carteira_id, p_incidente_id) → jsonb
--          { incidente: <linha de incidentes>, partes: [{id, incidente_id, papel, nome, advogado_nome, oab}],
--            andamentos: [<linha de andamentos>] (data desc), depre: [{incidente_id, cnj, valor_acao, status, classe,
--            data_base, devedora, origem_cnjs, andamentos, ficha_crawled_at}],
--            campos: {incidente_id, valor_pago, titular_nome, titular_documento, acordo_homologado,
--                     data_ultimo_andamento} }
--          Mesmas formas de buscar_processo_detalhe / buscar_campos_grid_processo, mas de UM incidente: o parceiro
--          não recebe o processo nem incidentes fora da carteira. Incidente fora da carteira → 'forbidden'.
--        carteira_consultas_pagamento(p_carteira_id, p_processo_depre, p_limit) → jsonb (mesmo formato de
--          listar_consultas_pagamento). DEPRE de nenhum incidente da carteira → 'forbidden'.
--        enriquecer_saldo() → (limite integer, usados integer). Admin: (null, 0) = ilimitado.
--        enriquecer_reservar(p_processo_depre, p_carteira_id) → jsonb {consumo_id, limite, usados}
--          Admin: não consome, carteira dispensada → {consumo_id: null, limite: null, usados: 0}.
--          Parceiro: carteira obrigatória e dele, DEPRE de incidente dela; lock por usuário; teto atingido →
--          exception 'limite_enriquecer' (errcode P0001, detail = limite, hint = usados). Conta o consumo na hora.
--          Proteção do portal do TJSP: tentativas no mês (estornadas incluídas) ≤ 2× o limite (senão também
--          'limite_enriquecer'), e no máximo 3 disparos por minuto por login → 'enriquecer_aguarde' (P0001).
--          DEPRE aceito com ou sem pontuação; gravado/consultado no formato canônico NNNNNNN-DD.AAAA.8.26.0500.
--   5. enriquecer_estornar(p_consumo_id) → boolean: SÓ service_role (a edge function chama quando o worker falha).
--      Não é chamável por login: o parceiro estornaria a própria consulta e furaria o limite.
--   6. EXECUTE: RPCs de login → authenticated + service_role; helpers e estorno → só service_role. Classificação FOR-221.
--   7. Auto-checagem. 8. notify pgrst.
--
-- Mês = mês calendário em America/Sao_Paulo. Consumo estornado não conta.
-- Ordem: ANTES do deploy do frontend/edge function da FOR-235 (eles chamam estas RPCs). Seguro antes: só cria.
-- Teste pós-aplicação: sql/2026-11-30_for235_teste_pos_aplicacao.sql. Validação local: sql/sandbox/for235_validate_local.sh.
--
-- ROLLBACK. Copie as linhas entre os marcadores sem o prefixo "-- ":
-- ROLLBACK-BEGIN
-- begin;
-- set local role postgres;
-- set local lock_timeout = '15s';
-- drop function if exists public.carteira_incidente_detalhe(uuid, uuid);
-- drop function if exists public.carteira_consultas_pagamento(uuid, text, integer);
-- drop function if exists public.enriquecer_saldo();
-- drop function if exists public.enriquecer_reservar(text, uuid);
-- drop function if exists public.enriquecer_estornar(uuid);
-- drop function if exists public._carteira_tem_incidente(uuid, uuid);
-- drop function if exists public._carteira_tem_depre(uuid, text);
-- drop function if exists public._enriquecer_limite(uuid);
-- drop function if exists public._enriquecer_usados_mes(uuid);
-- drop function if exists public._depre_canonico(text);
-- drop function if exists public._enriquecer_max_por_minuto();
-- drop table if exists public.enriquecer_consumo;
-- alter table public.usuarios_limites drop column if exists max_enriquecer_mes;
-- delete from for221_backup.classificacao where nome in ('carteira_incidente_detalhe', 'carteira_consultas_pagamento',
--   'enriquecer_saldo', 'enriquecer_reservar', 'enriquecer_estornar', '_carteira_tem_incidente', '_carteira_tem_depre',
--   '_enriquecer_limite', '_enriquecer_usados_mes', '_depre_canonico', '_enriquecer_max_por_minuto');
-- notify pgrst, 'reload schema';
-- commit;
-- ROLLBACK-END
-- =====================================================================================================

begin;
set local role postgres;
set local lock_timeout = '15s';
set local statement_timeout = '60s';

-- ---------------------------------------------------------------------------------------------------
-- 1. Pré-requisitos
-- ---------------------------------------------------------------------------------------------------
do $for235_pre$
begin
  if to_regprocedure('public._carteira_guard()') is null or to_regprocedure('public._carteira_acesso(uuid)') is null
     or to_regclass('public.carteira_itens') is null or to_regclass('public.carteiras') is null then
    raise exception 'FOR-235: FOR-222 não aplicada (faltam _carteira_guard/_carteira_acesso/carteiras/carteira_itens).';
  end if;
  if to_regclass('for221_backup.classificacao') is null
     or not exists (select 1 from for221_backup.classificacao where classe = 'admin_ou_parceiro') then
    raise exception 'FOR-235: FOR-226 não aplicada (classe admin_ou_parceiro ausente em for221_backup.classificacao).';
  end if;
  if to_regclass('public.usuarios_limites') is null then
    raise exception 'FOR-235: FOR-227 não aplicada (public.usuarios_limites ausente).';
  end if;
  if to_regprocedure('public._conta_desativada()') is null or to_regprocedure('public.carteira_obter(uuid)') is null then
    raise exception 'FOR-235: FOR-232/233 não aplicadas (_conta_desativada / carteira_obter ausentes).';
  end if;
  if to_regclass('public.pagamentos_consultas_log') is null or to_regclass('public.djen_depre') is null
     or to_regclass('public.precatorios_pagamentos') is null then
    raise exception 'FOR-235: tabelas de DEPRE/pagamentos ausentes (djen_depre, pagamentos_consultas_log, precatorios_pagamentos).';
  end if;
end
$for235_pre$;

-- ---------------------------------------------------------------------------------------------------
-- 2. Limite e consumo
-- ---------------------------------------------------------------------------------------------------
-- default no ADD COLUMN preenche as linhas existentes com 1000 (parceiros já cadastrados ficam com o padrão)
alter table public.usuarios_limites add column if not exists max_enriquecer_mes integer default 1000;
do $for235_chk_col$
begin
  if not exists (select 1 from pg_constraint where conname = 'usuarios_limites_max_enriquecer_mes_check'
                    and conrelid = 'public.usuarios_limites'::regclass) then
    alter table public.usuarios_limites add constraint usuarios_limites_max_enriquecer_mes_check
      check (max_enriquecer_mes is null or max_enriquecer_mes >= 0);
  end if;
end
$for235_chk_col$;
comment on column public.usuarios_limites.max_enriquecer_mes is
  'FOR-235: "Enriquecer precatório" — consultas de valor pago ao TJSP por mês (America/Sao_Paulo). null = ilimitado. Sem linha = 1000.';

create table if not exists public.enriquecer_consumo (
  id             uuid primary key default gen_random_uuid(),
  user_id        uuid not null,
  carteira_id    uuid,
  processo_depre text not null,
  criado_em      timestamptz not null default now(),
  estornado_em   timestamptz
);
create index if not exists enriquecer_consumo_user_criado_idx on public.enriquecer_consumo (user_id, criado_em);
alter table public.enriquecer_consumo enable row level security;   -- sem policy: só dono/service_role
revoke all on public.enriquecer_consumo from public, anon, authenticated;
comment on table public.enriquecer_consumo is
  'FOR-235: uma linha por consulta de valor pago disparada por parceiro (admin não consome). estornado_em = falha do worker.';

-- ---------------------------------------------------------------------------------------------------
-- 3. Helpers internos
-- ---------------------------------------------------------------------------------------------------
create or replace function public._carteira_tem_incidente(p_carteira_id uuid, p_incidente_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.carteira_itens ci
     where ci.carteira_id = p_carteira_id and ci.tipo = 'incidente' and ci.incidente_id = p_incidente_id
    union all
    select 1 from public.carteira_itens ci
      join public.incidentes i on i.processo_id = ci.processo_id
     where ci.carteira_id = p_carteira_id and ci.tipo = 'processo' and i.id = p_incidente_id
  );
$$;

-- DEPRE (.0500) no formato canônico NNNNNNN-DD.AAAA.8.26.0500 (o formato de incidentes.numero_depre e do log),
-- aceitando a entrada com ou sem pontuação. Qualquer outra coisa → null.
create or replace function public._depre_canonico(p_processo_depre text)
returns text
language sql
immutable
security definer
set search_path = public
as $$
  select case when d ~ '^\d{13}8260500$'
              then substr(d, 1, 7) || '-' || substr(d, 8, 2) || '.' || substr(d, 10, 4) || '.8.26.0500' end
    from (select regexp_replace(coalesce(p_processo_depre, ''), '\D', '', 'g') as d) x
   where coalesce(p_processo_depre, '') ~ '^\s*(\d{7}-?\d{2}\.?\d{4}\.?8\.?26\.?0500|\d{20})\s*$';
$$;

-- Parte dos (poucos) incidentes com esse numero_depre (btree idx_incidentes_numero_depre) e confere cada um na
-- carteira — não monta a carteira inteira.
create or replace function public._carteira_tem_depre(p_carteira_id uuid, p_processo_depre text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.incidentes i
     where i.numero_depre = public._depre_canonico(p_processo_depre)
       and public._carteira_tem_incidente(p_carteira_id, i.id)
  );
$$;

-- disparos por minuto por login (cada consulta ocupa o worker 45–80 s numa fila de concorrência 1)
create or replace function public._enriquecer_max_por_minuto()
returns integer
language sql
immutable
security definer
set search_path = public
as $$ select 3 $$;

create or replace function public._enriquecer_limite(p_user_id uuid)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  -- linha existe → o valor dela (null = ilimitado); sem linha → padrão 1000
  select case when exists (select 1 from public.usuarios_limites ul where ul.user_id = p_user_id)
              then (select ul.max_enriquecer_mes from public.usuarios_limites ul where ul.user_id = p_user_id)
              else 1000 end;
$$;

create or replace function public._enriquecer_usados_mes(p_user_id uuid)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select count(*)::integer
    from public.enriquecer_consumo c
   where c.user_id = p_user_id
     and c.estornado_em is null
     and c.criado_em >= (date_trunc('month', now() at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo');
$$;

-- ---------------------------------------------------------------------------------------------------
-- 4. RPCs de login
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_incidente_detalhe(p_carteira_id uuid, p_incidente_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_inc public.incidentes;
begin
  perform public._carteira_guard();
  perform public._carteira_acesso(p_carteira_id);   -- dono ou admin; inexistente/nulo → 'forbidden'
  if p_incidente_id is null or not public._carteira_tem_incidente(p_carteira_id, p_incidente_id) then
    raise exception 'forbidden' using errcode = '42501', hint = 'FOR-235: incidente fora da carteira';
  end if;

  select * into v_inc from public.incidentes i where i.id = p_incidente_id;
  if v_inc.id is null then
    raise exception 'forbidden' using errcode = '42501', hint = 'FOR-235: incidente inexistente';
  end if;

  return jsonb_build_object(
    'incidente',  to_jsonb(v_inc),
    'partes',     coalesce((select jsonb_agg(jsonb_build_object(
                     'id', pt.id, 'incidente_id', pt.incidente_id, 'papel', pt.papel,
                     'nome', pt.nome, 'advogado_nome', pt.advogado_nome, 'oab', pt.oab))
                   from public.partes pt where pt.incidente_id = v_inc.id), '[]'::jsonb),
    'andamentos', coalesce((select jsonb_agg(to_jsonb(a) order by a.data desc nulls last)
                   from public.andamentos a where a.incidente_id = v_inc.id), '[]'::jsonb),
    'depre',      case when v_inc.numero_depre is null then '[]'::jsonb else
                  coalesce((select jsonb_agg(jsonb_build_object(
                     'incidente_id', v_inc.id, 'cnj', dd.cnj, 'valor_acao', dd.valor_acao,
                     'status', dd.status, 'classe', dd.classe, 'data_base', dd.data_base,
                     'devedora', dd.devedora, 'origem_cnjs', dd.origem_cnjs,
                     'andamentos', coalesce(dd.andamentos, '[]'::jsonb),
                     'ficha_crawled_at', dd.ficha_crawled_at))
                   from public.djen_depre dd
                   where dd.cnj_normalizado = regexp_replace(v_inc.numero_depre, '\D', '', 'g')), '[]'::jsonb) end,
    'campos',     jsonb_build_object(
                     'incidente_id', v_inc.id,
                     'valor_pago', (select sum(pg.valor)::bigint from public.precatorios_pagamentos pg
                                     where pg.processo_depre = v_inc.numero_depre),
                     'titular_nome', (select d.titular_nome from public.djen_depre d
                                       where d.cnj_normalizado = regexp_replace(coalesce(v_inc.numero_depre, ''), '\D', '', 'g') limit 1),
                     'titular_documento', (select d.titular_documento from public.djen_depre d
                                       where d.cnj_normalizado = regexp_replace(coalesce(v_inc.numero_depre, ''), '\D', '', 'g') limit 1),
                     'acordo_homologado', (select d.acordo_homologado from public.djen_depre d
                                       where d.cnj_normalizado = regexp_replace(coalesce(v_inc.numero_depre, ''), '\D', '', 'g') limit 1),
                     'data_ultimo_andamento', (select max(a.data) from public.andamentos a where a.incidente_id = v_inc.id))
  );
end;
$$;

create or replace function public.carteira_consultas_pagamento(p_carteira_id uuid, p_processo_depre text,
                                                               p_limit integer default 20)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  perform public._carteira_guard();
  perform public._carteira_acesso(p_carteira_id);
  if not public._carteira_tem_depre(p_carteira_id, p_processo_depre) then
    raise exception 'forbidden' using errcode = '42501', hint = 'FOR-235: DEPRE fora da carteira';
  end if;
  -- mesmo corpo de listar_consultas_pagamento (FOR-171), pelo formato canônico (o do log)
  return coalesce((
    select jsonb_agg(to_jsonb(t) order by t.iniciada_em desc)
      from (
        select iniciada_em, finalizada_em, origem, resultado, tentativas, situacao,
               qtd_pagamentos, data_consulta_portal, left(erro, 300) as erro, etapa_falha, passos
          from public.pagamentos_consultas_log
         where processo_depre = public._depre_canonico(p_processo_depre)
         order by iniciada_em desc
         limit least(greatest(coalesce(p_limit, 20), 1), 50)
      ) t
  ), '[]'::jsonb);
end;
$$;

create or replace function public.enriquecer_saldo()
returns table (limite integer, usados integer)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  perform public._carteira_guard();
  if public.is_admin() then
    return query select null::integer, 0;
    return;
  end if;
  return query select public._enriquecer_limite(auth.uid()), public._enriquecer_usados_mes(auth.uid());
end;
$$;

create or replace function public.enriquecer_reservar(p_processo_depre text, p_carteira_id uuid default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_uid    uuid := auth.uid();
  v_depre  text;
  v_limite integer;
  v_usados integer;
  v_id     uuid;
begin
  perform public._carteira_guard();
  v_depre := public._depre_canonico(p_processo_depre);
  if v_depre is null then
    raise exception 'processo_depre_invalido' using errcode = '22023', hint = 'esperado NNNNNNN-DD.AAAA.8.26.0500';
  end if;
  if public.is_admin() then
    return jsonb_build_object('consumo_id', null, 'limite', null, 'usados', 0);
  end if;

  -- parceiro: carteira obrigatória, dele, com esse DEPRE
  perform public._carteira_acesso(p_carteira_id);
  if not public._carteira_tem_depre(p_carteira_id, v_depre) then
    raise exception 'forbidden' using errcode = '42501', hint = 'FOR-235: DEPRE fora da carteira';
  end if;

  -- serializa as reservas do mesmo usuário (duas abas ao mesmo tempo não furam o teto)
  perform pg_advisory_xact_lock(hashtextextended('for235:enriquecer:' || v_uid::text, 0));
  v_limite := public._enriquecer_limite(v_uid);
  v_usados := public._enriquecer_usados_mes(v_uid);
  if v_limite is not null and v_usados >= v_limite then
    raise exception 'limite_enriquecer' using errcode = 'P0001', detail = v_limite::text, hint = v_usados::text;
  end if;
  -- Proteção do portal do TJSP (o IP do worker): consultas que falham são estornadas e não contam no limite, mas
  -- chegaram ao TJSP. Teto de tentativas no mês (estornadas incluídas) = 2× o limite, e no máximo
  -- _enriquecer_max_por_minuto() disparos por minuto (vale também para quem é ilimitado).
  if v_limite is not null and (select count(*) from public.enriquecer_consumo c
                                where c.user_id = v_uid
                                  and c.criado_em >= (date_trunc('month', now() at time zone 'America/Sao_Paulo')
                                                      at time zone 'America/Sao_Paulo')) >= 2 * v_limite then
    raise exception 'limite_enriquecer' using errcode = 'P0001', detail = v_limite::text, hint = v_usados::text;
  end if;
  if (select count(*) from public.enriquecer_consumo c
       where c.user_id = v_uid and c.criado_em > now() - interval '1 minute') >= public._enriquecer_max_por_minuto() then
    raise exception 'enriquecer_aguarde' using errcode = 'P0001', detail = public._enriquecer_max_por_minuto()::text;
  end if;

  insert into public.enriquecer_consumo (user_id, carteira_id, processo_depre)
  values (v_uid, p_carteira_id, v_depre)
  returning id into v_id;

  return jsonb_build_object('consumo_id', v_id, 'limite', v_limite, 'usados', v_usados + 1);
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 5. Estorno (só service_role)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.enriquecer_estornar(p_consumo_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  update public.enriquecer_consumo set estornado_em = now()
   where id = p_consumo_id and estornado_em is null;
  return found;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 6. EXECUTE e classificação FOR-221
-- ---------------------------------------------------------------------------------------------------
revoke all on function
  public.carteira_incidente_detalhe(uuid, uuid), public.carteira_consultas_pagamento(uuid, text, integer),
  public.enriquecer_saldo(), public.enriquecer_reservar(text, uuid), public.enriquecer_estornar(uuid),
  public._carteira_tem_incidente(uuid, uuid), public._carteira_tem_depre(uuid, text),
  public._enriquecer_limite(uuid), public._enriquecer_usados_mes(uuid),
  public._depre_canonico(text), public._enriquecer_max_por_minuto()
  from public, anon, authenticated;
grant execute on function
  public.carteira_incidente_detalhe(uuid, uuid), public.carteira_consultas_pagamento(uuid, text, integer),
  public.enriquecer_saldo(), public.enriquecer_reservar(text, uuid)
  to authenticated, service_role;
grant execute on function
  public.enriquecer_estornar(uuid), public._carteira_tem_incidente(uuid, uuid), public._carteira_tem_depre(uuid, text),
  public._enriquecer_limite(uuid), public._enriquecer_usados_mes(uuid),
  public._depre_canonico(text), public._enriquecer_max_por_minuto()
  to service_role;

insert into for221_backup.classificacao (nome, classe, motivo) values
  ('carteira_incidente_detalhe',   'admin_ou_parceiro', 'FOR-235: painel do incidente na carteira (guard _carteira_guard)'),
  ('carteira_consultas_pagamento', 'admin_ou_parceiro', 'FOR-235: log de consultas TJSP no painel (guard _carteira_guard)'),
  ('enriquecer_saldo',             'admin_ou_parceiro', 'FOR-235: saldo do limite Enriquecer precatório (guard _carteira_guard)'),
  ('enriquecer_reservar',          'admin_ou_parceiro', 'FOR-235: edge disparar-valor-pago com o JWT do chamador (guard _carteira_guard)'),
  ('enriquecer_estornar',          'fechada',           'FOR-235: só service_role (edge disparar-valor-pago quando o worker falha)'),
  ('_carteira_tem_incidente',      'fechada',           'FOR-235: helper interno'),
  ('_carteira_tem_depre',          'fechada',           'FOR-235: helper interno'),
  ('_enriquecer_limite',           'fechada',           'FOR-235: helper interno'),
  ('_enriquecer_usados_mes',       'fechada',           'FOR-235: helper interno'),
  ('_depre_canonico',              'fechada',           'FOR-235: helper interno'),
  ('_enriquecer_max_por_minuto',   'fechada',           'FOR-235: helper interno')
on conflict (nome) do update set classe = excluded.classe, motivo = excluded.motivo;

-- ---------------------------------------------------------------------------------------------------
-- 7. Auto-checagem (qualquer falha desfaz tudo)
-- ---------------------------------------------------------------------------------------------------
do $for235_chk$
declare
  v_txt text;
begin
  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.proname in ('carteira_incidente_detalhe', 'carteira_consultas_pagamento', 'enriquecer_saldo', 'enriquecer_reservar')
     and (not p.prosecdef or coalesce(p.proconfig, '{}') <> '{search_path=public}'
          or position('perform public._carteira_guard();' in p.prosrc) = 0
          or position('perform public._carteira_guard();' in p.prosrc)
             > least(nullif(position('_carteira_acesso' in p.prosrc), 0), nullif(position('is_admin()' in p.prosrc), 0),
                     nullif(position('return' in lower(p.prosrc)), 0), 100000)
          or has_function_privilege('anon', p.oid, 'execute')
          or exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0)
          or not has_function_privilege('authenticated', p.oid, 'execute')
          or not has_function_privilege('service_role', p.oid, 'execute'));
  if v_txt is not null then raise exception 'FOR-235 check: guard/atributos/EXECUTE errados em: %', v_txt; end if;

  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.proname in ('enriquecer_estornar', '_carteira_tem_incidente', '_carteira_tem_depre', '_enriquecer_limite',
                       '_enriquecer_usados_mes', '_depre_canonico', '_enriquecer_max_por_minuto')
     and (not p.prosecdef or coalesce(p.proconfig, '{}') <> '{search_path=public}'
          or has_function_privilege('anon', p.oid, 'execute')
          or has_function_privilege('authenticated', p.oid, 'execute')
          or exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0)
          or not has_function_privilege('service_role', p.oid, 'execute'));
  if v_txt is not null then raise exception 'FOR-235 check: função interna executável por login ou atributos errados: %', v_txt; end if;

  if (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
        and proname in ('carteira_incidente_detalhe', 'carteira_consultas_pagamento', 'enriquecer_saldo',
                        'enriquecer_reservar', 'enriquecer_estornar')) <> 5 then
    raise exception 'FOR-235 check: overload inesperado nas RPCs da FOR-235';
  end if;
  if has_table_privilege('anon', 'public.enriquecer_consumo', 'select')
     or has_table_privilege('authenticated', 'public.enriquecer_consumo', 'select')
     or has_table_privilege('authenticated', 'public.enriquecer_consumo', 'insert')
     or not (select relrowsecurity from pg_class where oid = 'public.enriquecer_consumo'::regclass) then
    raise exception 'FOR-235 check: enriquecer_consumo legível/gravável por login ou sem RLS';
  end if;
  if (select count(*) from for221_backup.classificacao
       where nome in ('carteira_incidente_detalhe', 'carteira_consultas_pagamento', 'enriquecer_saldo',
                      'enriquecer_reservar', 'enriquecer_estornar', '_carteira_tem_incidente', '_carteira_tem_depre',
                      '_enriquecer_limite', '_enriquecer_usados_mes', '_depre_canonico', '_enriquecer_max_por_minuto')) <> 11 then
    raise exception 'FOR-235 check: classificação ausente';
  end if;
  raise notice 'FOR-235 SQL: ok';
end
$for235_chk$;

notify pgrst, 'reload schema';

commit;
