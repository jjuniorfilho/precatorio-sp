-- =====================================================================================================
-- FOR-221 — Fecha EXECUTE das funções de `public` para PUBLIC/anon + guard por papel nas RPCs do
--           /admin e do worker. Base para a FOR-222 (helpers is_admin / is_admin_or_crawler).
--
-- EVIDÊNCIA (prod, 2026-11-28, só metadados — nenhuma função foi chamada):
--   select p.oid::regprocedure, p.prosecdef, l.lanname, p.proacl
--     from pg_proc p join pg_language l on l.oid = p.prolang
--    where p.pronamespace = 'public'::regnamespace and pg_get_userbyid(p.proowner) = 'postgres';
--   → 110 funções; 88 executáveis por anon (77 security definer), inclusive buscar_processos_incidente,
--     buscar_processo_detalhe, lookup_precatorios_lote (CPF/CNPJ completo), precatorios_delete_fonte,
--     precatorios_insert_lote, coleta_config_set_enabled, requeue_failed, enqueue_crawler_job*.
--   select defaclacl from pg_default_acl where defaclrole = 'postgres'::regrole and defaclobjtype = 'f';
--   → schema public: {postgres,anon,authenticated,service_role}=X  (+ default global do Postgres: PUBLIC=X)
--   Inventário e classificação completos: .claude/sessions/for-221-rpcs-anon-seguranca/architecture.md §4.
--
-- O QUE FAZ (uma transação; idempotente — pode rodar de novo):
--   1. Helpers: is_admin(), is_admin_or_crawler(), is_internal_call(), assert_admin(), assert_admin_or_crawler().
--   2. Backup (definição + ACL de cada função + default ACL) em for221_backup.* — schema NÃO exposto pelo PostgREST.
--      Só grava na 1ª execução (on conflict do nothing): o rollback sempre volta ao estado ANTERIOR à FOR-221.
--   3. Classificação (for221_backup.classificacao, por NOME): 27 'admin', 27 'worker', 54 nomes 'fechada'
--      (= 56 funções: _where_processo_incidente tem 3 overloads).
--      Falha se existir função de public (dono postgres) fora da classificação → drift desde o diagnóstico.
--   4. Guard injetado a partir da definição VIVA (pg_get_functiondef no momento do apply):
--        plpgsql → `perform public.assert_X(); /* FOR-221 guard */` logo após o 1º `begin` do corpo;
--        sql     → `select public.assert_X(); /* FOR-221 guard */` como 1ª instrução (sql security definer nunca
--                  é inlinada, então isto não muda o plano; buscar/contar_processos_incidente só ganham o perform).
--   5. EXECUTE: revoga PUBLIC e anon de TODAS; authenticated só nas 54 com guard; service_role mantém todas.
--   6. Default privileges: funções novas do postgres nascem sem PUBLIC/anon.
--   7. Auto-checagem: se qualquer invariante falhar, RAISE → a transação inteira é desfeita.
--
-- ORDEM DE APLICAÇÃO (runbook completo no PR):
--   0) sql/2026-11-28_for221_0_crawler_app_metadata.sql  (role=crawler no login dos workers)
--   1) workers renovam o token (≤1 h sozinhos, ou restart) — conferir que estão processando
--   2) ESTE arquivo
--   3) sql/2026-11-28_for221_2_teste_pos_aplicacao.sql   (relatório; termina em RAISE EXCEPTION de propósito)
--   4) node worker-crawler/scripts/status-quadro.mjs  +  cron.job_run_details
--   ROLLBACK: sql/2026-11-28_for221_9_rollback.sql
--
-- Sandbox: sql/sandbox/for221_validate_local.sh (roda este arquivo com `for221.sandbox=on`, que só relaxa a
--          checagem de "função listada mas ausente" — o sandbox tem só um subconjunto das funções).
-- =====================================================================================================

begin;
set local role postgres;   -- objetos novos com dono postgres mesmo se o editor rodar como superusuário
set local lock_timeout = '15s';
set local statement_timeout = '120s';

-- ---------------------------------------------------------------------------------------------------
-- 1. Helpers
-- ---------------------------------------------------------------------------------------------------

-- Admin = app_metadata.role 'admin' OU chamada com service_role (edge/server functions; já tem BYPASSRLS).
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(auth.jwt() ->> 'role', '') = 'service_role'
      or coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'admin'
$$;

create or replace function public.is_admin_or_crawler()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.is_admin()
      or coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'crawler'
$$;

-- Chamada interna: sem request do PostgREST (pg_cron, SQL Editor, conexão direta: request.jwt.claims ausente)
-- ou executando dentro de trigger (ex.: anon INSERT leads → trg_leads_enfileira_crawler → enqueue_crawler_job;
-- worker INSERT partes → trg_partes_qtd_* → recalcula_qtd_partes_ativas). Via PostgREST os claims sempre existem
-- (anon inclusive) e pg_trigger_depth() = 0 numa chamada RPC direta. NÃO usar em RLS (é só para os assert_*).
create or replace function public.is_internal_call()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select auth.jwt() is null or pg_trigger_depth() > 0
$$;

create or replace function public.assert_admin()
returns void
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not (public.is_admin() or public.is_internal_call()) then
    raise exception 'forbidden' using errcode = '42501', hint = 'FOR-221: requer app_metadata.role = admin';
  end if;
end;
$$;

create or replace function public.assert_admin_or_crawler()
returns void
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not (public.is_admin_or_crawler() or public.is_internal_call()) then
    raise exception 'forbidden' using errcode = '42501', hint = 'FOR-221: requer app_metadata.role = admin ou crawler';
  end if;
end;
$$;

revoke all on function public.is_admin(), public.is_admin_or_crawler(), public.is_internal_call(),
                       public.assert_admin(), public.assert_admin_or_crawler()
  from public, anon, authenticated;
grant execute on function public.is_admin(), public.is_admin_or_crawler() to authenticated, service_role;
grant execute on function public.is_internal_call(), public.assert_admin(), public.assert_admin_or_crawler()
  to service_role;

-- ---------------------------------------------------------------------------------------------------
-- 2. Backup (schema não exposto; só a 1ª execução grava)
-- ---------------------------------------------------------------------------------------------------
create schema if not exists for221_backup;
revoke all on schema for221_backup from public, anon, authenticated;

create table if not exists for221_backup.funcoes (
  fn_oid     oid primary key,
  assinatura text not null,
  def        text not null,   -- pg_get_functiondef ANTES da FOR-221
  prosrc     text not null,
  acl        aclitem[],       -- proacl ANTES da FOR-221 (null = default: PUBLIC + dono)
  backup_em  timestamptz not null default now()
);

create table if not exists for221_backup.default_acl as
  select defaclrole::regrole::text as role, defaclnamespace, defaclobjtype, defaclacl, now() as backup_em
    from pg_default_acl
   where defaclrole = 'postgres'::regrole and defaclobjtype = 'f';

insert into for221_backup.funcoes (fn_oid, assinatura, def, prosrc, acl)
select p.oid, p.oid::regprocedure::text, pg_get_functiondef(p.oid), p.prosrc, p.proacl
  from pg_proc p
 where p.pronamespace = 'public'::regnamespace
   and pg_get_userbyid(p.proowner) = 'postgres'
   and p.prokind = 'f'
   and p.proname not in ('is_admin', 'is_admin_or_crawler', 'is_internal_call', 'assert_admin', 'assert_admin_or_crawler')
on conflict (fn_oid) do nothing;

revoke all on all tables in schema for221_backup from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------------
-- 3. Classificação (inventário de 2026-11-28; ver architecture.md §4)
-- ---------------------------------------------------------------------------------------------------
create table if not exists for221_backup.classificacao (
  nome   text primary key,
  classe text not null check (classe in ('admin', 'worker', 'fechada', 'helper')),
  motivo text not null
);
truncate for221_backup.classificacao;

insert into for221_backup.classificacao (nome, classe, motivo) values
  -- ---- admin (/admin logado, role=admin) — guard assert_admin --------------------------------
  ('buscar_advogado_detalhe',            'admin', 'frontend src/lib/api/advogados.ts'),
  ('buscar_advogados',                   'admin', 'frontend src/lib/api/advogados.ts'),
  ('set_parceria_status',                'admin', 'frontend src/lib/api/advogados.ts'),
  ('buscar_campos_grid_processo',        'admin', 'frontend src/lib/api/processos.ts'),
  ('buscar_processo_detalhe',            'admin', 'frontend src/lib/api/processos.ts'),
  ('buscar_processos',                   'admin', 'frontend src/lib/api/processos.ts'),
  ('buscar_processos_agrupado',          'admin', 'frontend src/lib/api/processos.ts'),
  ('buscar_processos_incidente',         'admin', 'frontend src/lib/api/processos.ts (grid)'),
  ('contar_processos_incidente',         'admin', 'frontend src/lib/api/processos.ts (grid)'),
  ('partes_passivas_buscar',             'admin', 'frontend src/lib/api/processos.ts'),
  ('partes_passivas_mais_comuns',        'admin', 'frontend src/lib/api/processos.ts'),
  ('listar_consultas_pagamento',         'admin', 'frontend src/lib/api/processos.ts'),
  ('coleta_config_listar',               'admin', 'frontend src/lib/api/coleta.ts'),
  ('coleta_config_set_enabled',          'admin', 'frontend src/lib/api/coleta.ts'),
  ('coleta_runs_recentes',               'admin', 'frontend src/lib/api/coleta.ts'),
  ('djen_dias_recentes',                 'admin', 'frontend src/lib/api/coleta.ts'),
  ('crawler_queue_status_counts',        'admin', 'frontend src/lib/api/coleta.ts'),
  ('crawler_ritmo_processamento',        'admin', 'frontend src/lib/api/coleta.ts'),
  ('crawler_queue_erro_categoria_counts','admin', 'frontend src/lib/api/coleta.ts'),
  ('pagamentos_consultas_resumo',        'admin', 'frontend src/lib/api/coleta.ts'),
  ('requeue_failed',                     'admin', 'frontend src/lib/api/coleta.ts'),
  ('coleta_runs_ultima_por_padrao',      'admin', 'frontend src/lib/api/coleta-graficos.ts'),
  ('crawler_execucoes_recentes',         'admin', 'frontend src/lib/api/coleta-graficos.ts'),
  ('pagamentos_consultas_recentes',      'admin', 'frontend src/lib/api/coleta-graficos.ts'),
  ('crawler_execucoes_por_hora',         'admin', 'frontend src/lib/api/coleta-graficos.ts'),
  ('crawler_fila_pendente_tendencia',    'admin', 'frontend src/lib/api/coleta-graficos.ts'),
  ('erros_por_categoria_24h',            'admin', 'frontend src/lib/api/coleta-graficos.ts'),
  -- ---- worker (login crawler@) + admin + service_role — guard assert_admin_or_crawler -------------
  ('claim_crawler_jobs',                 'worker', 'worker-crawler/src/supabase.ts'),
  ('complete_crawler_job',               'worker', 'worker-crawler/src/supabase.ts'),
  ('fail_crawler_job',                   'worker', 'worker-crawler/src/supabase.ts'),
  ('skip_crawler_job',                   'worker', 'worker-crawler/src/supabase.ts'),
  ('reset_orfaos_crawler_queue',         'worker', 'worker-crawler/src/supabase.ts'),
  ('classify_processo',                  'worker', 'worker-crawler/src/supabase.ts; classify_all (manual)'),
  ('classify_incidentes',                'worker', 'worker-crawler/src/reclassify-oc.ts; cron backfill_numero_depre_tick'),
  ('enqueue_crawler_job',                'worker', 'worker ingest-*/refresh-ativos; edge functions (service_role); trigger de leads'),
  ('enqueue_crawler_job_forcado',        'worker', 'worker-crawler/src/ingest-oab-cpopg.ts; cron enfileira_*_tick'),
  ('priorizar_jobs_manual',              'worker', 'worker-crawler/src/ingest-oab-cpopg.ts'),
  ('merge_legado_processo',              'worker', 'worker-crawler/src/supabase.ts'),
  ('merge_legado_incidente',             'worker', 'worker-crawler/src/supabase.ts'),
  ('merge_legado_processo_para_cumprimento','worker','worker-crawler/src/supabase.ts'),
  ('merge_legado_cumprimento_para_principal','worker','worker-crawler/src/supabase.ts'),
  ('vincular_numero_depre_reverso',      'worker', 'worker-crawler/src/supabase.ts'),
  ('upsert_precatorios_pagamentos',      'worker', 'worker-crawler/src/supabase.ts'),
  ('marcar_pagamentos_consultado',       'worker', 'worker-crawler/src/supabase.ts'),
  ('registrar_consulta_pagamento',       'worker', 'worker-crawler/src/supabase.ts'),
  ('registrar_progresso_consulta_pagamento','worker','worker-crawler/src/supabase.ts'),
  ('listar_incidentes_para_refresh',     'worker', 'worker-crawler/src/refresh-ativos.ts'),
  ('listar_processos_para_reclassificar','worker', 'worker-crawler/src/reclassify-oc.ts'),
  ('buscar_incidentes_processo',         'worker', 'worker-crawler/src/reclassify-oc.ts + frontend processos.ts'),
  ('precatorios_delete_fonte',           'worker', 'worker-crawler/src/import-depre-pdf.ts'),
  ('precatorios_insert_lote',            'worker', 'worker-crawler/src/import-depre-pdf.ts'),
  ('backfill_oficio_incidentes_lote_worker','worker','worker-crawler/src/backfill-oficio.ts'),
  ('crawler_status_quadro',              'worker', 'worker-crawler/scripts/status-quadro.mjs'),
  ('recalcula_qtd_partes_ativas',        'worker', 'trigger INVOKER trg_partes_qtd_* (escrita do worker em partes)'),
  -- ---- fechadas: sem EXECUTE para PUBLIC/anon/authenticated (postgres e service_role mantêm) --------
  ('enqueue_stale_processos',            'fechada', 'pg_cron refresh-stale-hourly'),
  ('refresh_mv_advogados',               'fechada', 'pg_cron'),
  ('refresh_mv_advogado_carteira',       'fechada', 'pg_cron'),
  ('refresh_mv_resumo_descobertas',      'fechada', 'pg_cron'),
  ('refresh_mv_processos_agrupado',      'fechada', 'pg_cron'),
  ('refresh_mv_partes_passivas_mais_comuns','fechada','pg_cron'),
  ('backfill_numero_depre_tick',         'fechada', 'pg_cron'),
  ('enfileira_sem_titular_tick',         'fechada', 'pg_cron'),
  ('reprocessa_incidentes_sem_andamentos_tick','fechada','pg_cron'),
  ('for202_backfill_cessao_credito_tick','fechada', 'pg_cron (já fechada)'),
  ('update_updated_at',                  'fechada', 'trigger'),
  ('sync_em_cumprimento_real',           'fechada', 'trigger'),
  ('sync_em_cumprimento_on_cumprimento_change','fechada','trigger'),
  ('tg_crawler_queue_segredo_justica',   'fechada', 'trigger'),
  ('trg_andamentos_oficio_ins',          'fechada', 'trigger'),
  ('trg_andamentos_oficio_del',          'fechada', 'trigger'),
  ('trg_djen_depre_valor_para_incidentes','fechada','trigger'),
  ('trg_incidentes_segredo_justica',     'fechada', 'trigger'),
  ('trg_incidentes_valor_depre',         'fechada', 'trigger'),
  ('trg_partes_qtd_ins',                 'fechada', 'trigger'),
  ('trg_partes_qtd_del',                 'fechada', 'trigger'),
  ('trg_partes_qtd_upd',                 'fechada', 'trigger'),
  ('trg_processos_segredo_justica_marca','fechada', 'trigger'),
  ('trg_leads_enfileira_crawler',        'fechada', 'trigger (já fechada)'),
  ('_where_processo_incidente',          'fechada', 'interna (buscar/contar_processos_incidente)'),
  ('recalcula_oficio_incidentes',        'fechada', 'interna (trg_andamentos_oficio_*, backfill_oficio_incidentes_lote)'),
  ('enfileirar_processos_lead',          'fechada', 'interna (trigger de leads; já fechada)'),
  ('backfill_oficio_incidentes_lote',    'fechada', 'interna (já fechada)'),
  ('backfill_oficio_incidentes_loop',    'fechada', 'manual (já fechada)'),
  ('backfill_qtd_partes_ativas_lote',    'fechada', 'interna (já fechada)'),
  ('backfill_qtd_partes_ativas_loop',    'fechada', 'interna (já fechada)'),
  ('backfill_qtd_partes_ativas_tick',    'fechada', 'manual (já fechada)'),
  ('obter_progresso_consulta_pagamento', 'fechada', 'server function service_role (já fechada)'),
  ('diag_acordo_depre',                  'fechada', 'manual (SQL Editor)'),
  ('diag_acordo_homologado',             'fechada', 'manual (SQL Editor)'),
  ('diag_cessao_credito',                'fechada', 'manual (SQL Editor)'),
  ('diag_enqueue_stale_processos_source','fechada', 'manual (SQL Editor)'),
  ('diag_fila_0500',                     'fechada', 'manual (SQL Editor)'),
  ('diag_fila_0500_vs_total',            'fechada', 'manual (SQL Editor)'),
  ('diag_fila_por_origem',               'fechada', 'manual (SQL Editor)'),
  ('diag_incidentes_processo',           'fechada', 'manual (SQL Editor)'),
  ('diag_legado_queue',                  'fechada', 'manual (SQL Editor)'),
  ('diag_partes',                        'fechada', 'manual (SQL Editor)'),
  ('diag_partes_chave_composta',         'fechada', 'manual (SQL Editor)'),
  ('diag_status_lote',                   'fechada', 'manual (SQL Editor)'),
  ('classify_all',                       'fechada', 'manual'),
  ('calcular_oc',                        'fechada', 'sem chamador (pura)'),
  ('lookup_precatorios_lote',            'fechada', 'sem chamador em código (CPF!)'),
  ('precatorios_baixar_ausentes',        'fechada', 'sem chamador em código'),
  ('precatorios_insert_baixados',        'fechada', 'sem chamador em código'),
  ('priorizar_fila_0500',                'fechada', 'manual'),
  ('resumo_descobertas',                 'fechada', 'substituída por mv_resumo_descobertas (FOR-105)'),
  ('backfill_valor_depre_tick',          'fechada', 'manual (não está no cron)'),
  ('enfileira_depre_sem_ficha_tick',     'fechada', 'manual (não está no cron)'),
  -- ---- helpers desta migration ---------------------------------------------------------------
  ('is_admin',                           'helper', 'FOR-221/FOR-222: authenticated + service_role'),
  ('is_admin_or_crawler',                'helper', 'FOR-221/FOR-222: authenticated + service_role'),
  ('is_internal_call',                   'helper', 'FOR-221: só service_role'),
  ('assert_admin',                       'helper', 'FOR-221: só service_role'),
  ('assert_admin_or_crawler',            'helper', 'FOR-221: só service_role');

revoke all on all tables in schema for221_backup from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------------
-- 4 + 5. Drift, guard e EXECUTE
-- ---------------------------------------------------------------------------------------------------
do $for221$
declare
  v_sandbox boolean := coalesce(current_setting('for221.sandbox', true), '') = 'on';
  v_txt     text;
  r         record;
  v_n       integer;
  v_pos     integer;
  v_occ     integer;
  v_new_src text;
  v_def     text;
begin
  -- 4.1 drift: função de public (dono postgres) que não está na classificação
  select string_agg(p.oid::regprocedure::text, ', ' order by 1) into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and pg_get_userbyid(p.proowner) = 'postgres'
     and p.prokind = 'f'
     and not exists (select 1 from for221_backup.classificacao c where c.nome = p.proname);
  if v_txt is not null then
    raise exception 'FOR-221: funções de public fora da classificação (drift desde 2026-11-28): %. Classifique antes de aplicar.', v_txt;
  end if;

  -- 4.2 listadas mas ausentes / overload inesperado nas que recebem guard
  for r in select c.nome, c.classe,
                  (select count(*) from pg_proc p
                    where p.pronamespace = 'public'::regnamespace and p.proname = c.nome and p.prokind = 'f') as n
             from for221_backup.classificacao c
  loop
    if r.n = 0 and not v_sandbox then
      raise exception 'FOR-221: função classificada não existe mais em public: % (drift)', r.nome;
    end if;
    if r.n > 1 and r.classe in ('admin', 'worker') then
      raise exception 'FOR-221: % tem % overloads; o guard espera exatamente 1', r.nome, r.n;
    end if;
  end loop;

  -- 4.2b chamadores que NÃO são trigger: EXECUTE é checado contra o usuário que consulta quando a função é usada
  --      em view/MV, policy, default/generated, check ou índice. Fechar uma delas quebraria leitura/escrita do
  --      authenticated. Em 2026-11-28 só havia triggers (pg_depend); aborta se isso mudou.
  select string_agg(format('%s ← %s %s', d.refobjid::regprocedure, d.classid::regclass, d.objid), '; ') into v_txt
    from pg_depend d
    join pg_proc p on p.oid = d.refobjid
    join for221_backup.classificacao c on c.nome = p.proname and c.classe = 'fechada'
   where d.refclassid = 'pg_proc'::regclass
     and p.pronamespace = 'public'::regnamespace
     and d.classid in ('pg_rewrite'::regclass, 'pg_policy'::regclass, 'pg_attrdef'::regclass,
                       'pg_constraint'::regclass, 'pg_class'::regclass);
  if v_txt is not null then
    raise exception 'FOR-221: função a fechar é usada por view/policy/default/índice (EXECUTE do chamador): %', v_txt;
  end if;
  select string_agg(format('%s.%s', pol.tablename, pol.policyname), ', ') into v_txt
    from pg_policies pol
    join for221_backup.classificacao c on c.classe = 'fechada'
     and (coalesce(pol.qual, '') || ' ' || coalesce(pol.with_check, '')) ~ ('\m' || c.nome || '\s*\(');
  if v_txt is not null then
    raise exception 'FOR-221: policy chama função a fechar: %', v_txt;
  end if;
  -- trigger SECURITY INVOKER roda como quem escreve na tabela (ex.: worker = authenticated): se o corpo chamar uma
  -- função a fechar, a escrita passaria a falhar com permission denied (pg_depend não vê chamadas dentro do corpo).
  select string_agg(format('%s → %s', t.proname, c.nome), ', ') into v_txt
    from pg_proc t
    join for221_backup.classificacao c on c.classe = 'fechada' and c.nome <> t.proname
   where t.pronamespace = 'public'::regnamespace and not t.prosecdef
     and t.prorettype = 'trigger'::regtype
     and t.prosrc ~ ('\m' || c.nome || '\s*\(');
  if v_txt is not null then
    raise exception 'FOR-221: trigger INVOKER chama função a fechar: %', v_txt;
  end if;

  -- 4.3 guard (a partir da definição viva). Comentário de BLOCO de propósito: um `--` engoliria o resto da
  --     linha se o corpo original tiver código na mesma linha do `begin` / começar sem quebra de linha.
  for r in select p.oid, p.proname, l.lanname, p.prosrc,
                  case c.classe when 'admin' then 'assert_admin' else 'assert_admin_or_crawler' end as fn_assert
             from pg_proc p
             join pg_language l on l.oid = p.prolang
             join for221_backup.classificacao c on c.nome = p.proname and c.classe in ('admin', 'worker')
            where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
  loop
    continue when position('FOR-221 guard' in r.prosrc) > 0;   -- já aplicado

    if r.lanname = 'plpgsql' then
      v_pos := regexp_instr(r.prosrc, '\mbegin\M', 1, 1, 0, 'i');
      if v_pos = 0 then
        raise exception 'FOR-221: % (plpgsql) sem "begin" no corpo', r.proname;
      end if;
      v_new_src := left(r.prosrc, v_pos + 4)
                || format(E'\n  perform public.%s(); /* FOR-221 guard */', r.fn_assert)
                || substr(r.prosrc, v_pos + 5);
    elsif r.lanname = 'sql' then
      v_new_src := format(E'\n  select public.%s(); /* FOR-221 guard */\n', r.fn_assert) || r.prosrc;
    else
      raise exception 'FOR-221: linguagem inesperada % em %', r.lanname, r.proname;
    end if;

    v_def := pg_get_functiondef(r.oid);
    v_occ := (length(v_def) - length(replace(v_def, r.prosrc, ''))) / length(r.prosrc);
    if v_occ <> 1 then
      raise exception 'FOR-221: corpo de % aparece % vezes na definição; injeção abortada', r.proname, v_occ;
    end if;
    v_pos := strpos(v_def, r.prosrc);
    execute overlay(v_def placing v_new_src from v_pos for length(r.prosrc));
  end loop;

  -- 5. EXECUTE
  for r in select p.oid::regprocedure as fn, c.classe
             from pg_proc p
             join for221_backup.classificacao c on c.nome = p.proname and c.classe <> 'helper'
            where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
              and pg_get_userbyid(p.proowner) = 'postgres'
  loop
    execute format('revoke execute on function %s from public, anon', r.fn);
    if r.classe in ('admin', 'worker') then
      execute format('grant execute on function %s to authenticated, service_role', r.fn);
    else
      execute format('revoke execute on function %s from authenticated', r.fn);
      execute format('grant execute on function %s to service_role', r.fn);
    end if;
  end loop;
end
$for221$;

-- ---------------------------------------------------------------------------------------------------
-- 6. Default privileges — funções novas criadas pelo postgres
--    (o PUBLIC vem do default GLOBAL; a entrada do schema public é que concede anon)
-- ---------------------------------------------------------------------------------------------------
alter default privileges for role postgres revoke execute on functions from public;
alter default privileges for role postgres in schema public revoke execute on functions from anon;

-- ---------------------------------------------------------------------------------------------------
-- 7. Auto-checagem (qualquer falha desfaz tudo)
-- ---------------------------------------------------------------------------------------------------
do $for221_check$
declare
  v_txt text;
begin
  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace and pg_get_userbyid(p.proowner) = 'postgres' and p.prokind = 'f'
     and (has_function_privilege('anon', p.oid, 'execute')
          or p.proacl is null
          or exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0));
  if v_txt is not null then raise exception 'FOR-221 check: ainda executável por anon/PUBLIC: %', v_txt; end if;

  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p
    join for221_backup.classificacao c on c.nome = p.proname
   where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
     and has_function_privilege('authenticated', p.oid, 'execute')
         <> (c.classe in ('admin', 'worker') or c.nome in ('is_admin', 'is_admin_or_crawler'));
  if v_txt is not null then raise exception 'FOR-221 check: EXECUTE de authenticated diverge da classificação: %', v_txt; end if;

  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p
    join for221_backup.classificacao c on c.nome = p.proname
   where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
     and not has_function_privilege('service_role', p.oid, 'execute');
  if v_txt is not null then raise exception 'FOR-221 check: service_role perdeu EXECUTE: %', v_txt; end if;

  select string_agg(p.proname, ', ') into v_txt
    from pg_proc p
    join for221_backup.classificacao c on c.nome = p.proname
   where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
     and c.classe in ('admin', 'worker')
     and position(format('public.%s(); /* FOR-221 guard */',
                         case c.classe when 'admin' then 'assert_admin' else 'assert_admin_or_crawler' end)
                  in p.prosrc) = 0;
  if v_txt is not null then raise exception 'FOR-221 check: guard ausente/errado em: %', v_txt; end if;

  -- Só o default GLOBAL (namespace 0) e o do schema public: o Supabase tem outras entradas do role
  -- postgres (ex.: schema storage, concedendo anon) que esta migration não toca e não deve tocar.
  -- Sem esse filtro a checagem abortava em prod (2026-11-28) por causa do storage.
  if exists (select 1 from pg_default_acl d, aclexplode(d.defaclacl) a
              where d.defaclrole = 'postgres'::regrole and d.defaclobjtype = 'f'
                and d.defaclnamespace in (0, 'public'::regnamespace)
                and (a.grantee = 0 or a.grantee = 'anon'::regrole)) then
    raise exception 'FOR-221 check: default privileges ainda concedem EXECUTE a PUBLIC/anon';
  end if;
  if not exists (select 1 from pg_default_acl d
                  where d.defaclrole = 'postgres'::regrole and d.defaclobjtype = 'f' and d.defaclnamespace = 0) then
    raise exception 'FOR-221 check: default global (sem PUBLIC) não foi criado';
  end if;

  raise notice 'FOR-221: ok — guard em % funções, % fechadas (prod esperado: 54 e 56)',
    (select count(*) from pg_proc p join for221_backup.classificacao c on c.nome = p.proname
      where p.pronamespace = 'public'::regnamespace and p.prokind = 'f' and c.classe in ('admin', 'worker')),
    (select count(*) from pg_proc p join for221_backup.classificacao c on c.nome = p.proname
      where p.pronamespace = 'public'::regnamespace and p.prokind = 'f' and c.classe = 'fechada');
end
$for221_check$;

commit;
