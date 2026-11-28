-- =====================================================================================================
-- FOR-225 — Policies RLS "FOR ALL TO authenticated USING (true)" → só admin/crawler.
--
-- PROBLEMA: 13 tabelas de public deixam QUALQUER login ler, inserir, alterar e apagar direto pela REST.
--   Com o perfil parceiro (FOR-220) isso vira vazamento + escrita indevida. Decisão do humano (2026-11-28):
--   parceiro NÃO edita nem apaga processos; parceiro só lê por RPC (grid/carteira, security definer).
--
-- EVIDÊNCIA (prod, 2026-11-28, só catálogo):
--   select tablename, policyname, roles, cmd, qual, with_check from pg_policies where schemaname = 'public';
--   → 13 policies PERMISSIVE / ALL / {authenticated} / qual = true (lista exata no ROLLBACK abaixo).
--     Nenhuma policy de public tem roles contendo 'public'. As demais já exigem role = 'admin' ou são de anon.
--   pg_class: RLS ligado nas 13, sem FORCE, dono postgres (rolbypassrls = true) → RPCs security definer seguem
--   enxergando tudo; edge/server functions usam service_role (BYPASSRLS).
--
-- INVENTÁRIO DE USO DIRETO (sem RPC) — detalhes em .claude/sessions/for-225-rls-policies-authenticated/context.md
--   worker (login crawler):  coleta_runs, djen_dias, processos, partes, coleta_config, eproc_pendentes, djen_depre,
--                            djen_advogados, andamentos, incidentes, djen_link_diag → continua OK com role=crawler.
--   /admin (login admin):    só código morto (fetchProcessoDetalhe; a tela usa a RPC buscar_processo_detalhe).
--   edge/server functions:   service_role (ignora RLS).
--   anon (site público):     nenhum uso direto e nenhuma policy de anon nessas tabelas → nada a preservar.
--   triggers invoker entre tabelas do escopo (sync_em_cumprimento_*, trg_partes_qtd_*) só disparam em escrita de
--   admin/crawler → continuam passando.
--
-- O QUE FAZ (uma transação; idempotente):
--   0. Aborta se public.is_admin_or_crawler() (FOR-221) não existir ou não for executável por authenticated.
--   1. Em cada tabela: drop da policy aberta + create policy <tabela>_admin_ou_crawler FOR ALL TO authenticated
--      USING/WITH CHECK ((select public.is_admin_or_crawler())).
--      O "(select …)" vira InitPlan: a função (security definer, nunca inlinada) roda 1x por statement, e não 1x
--      por linha em incidentes (850k+) / andamentos.
--   2. Auto-checagem: falhou → RAISE → a transação inteira é desfeita.
--
-- EFEITO: admin, crawler e service_role como hoje. Parceiro / login sem papel: SELECT → 0 linhas; INSERT → 42501
--   (new row violates row-level security policy); UPDATE/DELETE → 0 linhas afetadas. Anon: continua sem policy.
--
-- ORDEM DE APLICAÇÃO:
--   1) FOR-221 inteira: passo 0 (app_metadata.role = 'crawler' no login dos workers), workers renovam o token
--      (≤1 h ou restart; conferir que estão processando), passo 1_revoke_e_guards, teste da FOR-221.
--      ⚠ Se ESTE arquivo for aplicado antes de o token do worker ter o claim 'crawler', o worker passa a ler 0
--        linhas e a falhar nas escritas diretas (coleta_runs, djen_*, partes…).
--   2) ESTE arquivo (SQL Editor). Pega ACCESS EXCLUSIVE nas 13 tabelas por instantes; lock_timeout 3s. Para não
--      cair por lock: pausar o worker (pm2 na VPS + launchd do Mac) e o cron de backfill (jobid 17) e conferir
--      pg_stat_activity sem query longa nessas tabelas. Se der "lock timeout", só rodar de novo.
--   3) sql/2026-11-28_for225_teste_pos_aplicacao.sql (relatório; termina em RAISE EXCEPTION de propósito).
--   4) Conferir o worker: node worker-crawler/scripts/status-quadro.mjs e coleta_runs recentes.
--
-- Sandbox: sql/sandbox/for225_validate_local.sh (aplica, testa a matriz de acesso, executa o ROLLBACK abaixo e
--          confere que o catálogo volta idêntico; reaplica e confere idempotência).
--
-- ROLLBACK (recria as policies EXATAS de antes; rodar no SQL Editor copiando sem o "-- " inicial):
-- ROLLBACK-BEGIN
-- begin;
-- set local lock_timeout = '15s';
-- drop policy if exists andamentos_admin_ou_crawler on public.andamentos;
-- drop policy if exists admin_all_andamentos on public.andamentos;
-- create policy admin_all_andamentos on public.andamentos as permissive for all to authenticated using (true) with check (true);
-- drop policy if exists classificacao_regras_admin_ou_crawler on public.classificacao_regras;
-- drop policy if exists admin_all_classificacao_regras on public.classificacao_regras;
-- create policy admin_all_classificacao_regras on public.classificacao_regras as permissive for all to authenticated using (true);
-- drop policy if exists coleta_config_admin_ou_crawler on public.coleta_config;
-- drop policy if exists admin_all_coleta_config on public.coleta_config;
-- create policy admin_all_coleta_config on public.coleta_config as permissive for all to authenticated using (true);
-- drop policy if exists coleta_runs_admin_ou_crawler on public.coleta_runs;
-- drop policy if exists coleta_runs_authenticated_all on public.coleta_runs;
-- create policy coleta_runs_authenticated_all on public.coleta_runs as permissive for all to authenticated using (true) with check (true);
-- drop policy if exists cumprimentos_admin_ou_crawler on public.cumprimentos;
-- drop policy if exists admin_all_cumprimentos on public.cumprimentos;
-- create policy admin_all_cumprimentos on public.cumprimentos as permissive for all to authenticated using (true) with check (true);
-- drop policy if exists djen_advogados_admin_ou_crawler on public.djen_advogados;
-- drop policy if exists djen_advogados_authenticated_all on public.djen_advogados;
-- create policy djen_advogados_authenticated_all on public.djen_advogados as permissive for all to authenticated using (true) with check (true);
-- drop policy if exists djen_depre_admin_ou_crawler on public.djen_depre;
-- drop policy if exists djen_depre_authenticated_all on public.djen_depre;
-- create policy djen_depre_authenticated_all on public.djen_depre as permissive for all to authenticated using (true) with check (true);
-- drop policy if exists djen_dias_admin_ou_crawler on public.djen_dias;
-- drop policy if exists djen_dias_authenticated_all on public.djen_dias;
-- create policy djen_dias_authenticated_all on public.djen_dias as permissive for all to authenticated using (true) with check (true);
-- drop policy if exists djen_link_diag_admin_ou_crawler on public.djen_link_diag;
-- drop policy if exists djen_link_diag_authenticated_all on public.djen_link_diag;
-- create policy djen_link_diag_authenticated_all on public.djen_link_diag as permissive for all to authenticated using (true) with check (true);
-- drop policy if exists eproc_pendentes_admin_ou_crawler on public.eproc_pendentes;
-- drop policy if exists eproc_pendentes_authenticated_all on public.eproc_pendentes;
-- create policy eproc_pendentes_authenticated_all on public.eproc_pendentes as permissive for all to authenticated using (true) with check (true);
-- drop policy if exists incidentes_admin_ou_crawler on public.incidentes;
-- drop policy if exists admin_all_incidentes on public.incidentes;
-- create policy admin_all_incidentes on public.incidentes as permissive for all to authenticated using (true) with check (true);
-- drop policy if exists partes_admin_ou_crawler on public.partes;
-- drop policy if exists admin_all_partes on public.partes;
-- create policy admin_all_partes on public.partes as permissive for all to authenticated using (true) with check (true);
-- drop policy if exists processos_admin_ou_crawler on public.processos;
-- drop policy if exists admin_all_processos on public.processos;
-- create policy admin_all_processos on public.processos as permissive for all to authenticated using (true) with check (true);
-- commit;
-- ROLLBACK-END
-- =====================================================================================================

begin;
set local role postgres;   -- dono das tabelas/policies, mesmo se o editor rodar como superusuário
-- DROP/CREATE POLICY pegam ACCESS EXCLUSIVE, que só é solto no commit. Enquanto um pedido espera na fila, todo
-- leitor novo da tabela (inclusive RPCs do site) espera atrás dele. Por isso: lock_timeout CURTO e as 13 tabelas
-- travadas num único LOCK TABLE logo abaixo (ou pega tudo, ou falha rápido sem segurar meio conjunto).
-- Falhou por lock? Rode de novo (idempotente) — de preferência com worker/cron de backfill parados (ver runbook no PR).
set local lock_timeout = '3s';
set local statement_timeout = '60s';

-- ---------------------------------------------------------------------------------------------------
-- 0. Pré-requisito: helper da FOR-221
-- ---------------------------------------------------------------------------------------------------
do $$
begin
  if to_regprocedure('public.is_admin_or_crawler()') is null then
    raise exception 'FOR-225: public.is_admin_or_crawler() não existe. Aplique a FOR-221 (sql/2026-11-28_for221_*) ANTES deste arquivo. Nada foi alterado.';
  end if;
  if not has_function_privilege('authenticated', 'public.is_admin_or_crawler()', 'EXECUTE') then
    raise exception 'FOR-225: authenticated não tem EXECUTE em public.is_admin_or_crawler() — a policy negaria tudo (inclusive admin/crawler). Confira a FOR-221. Nada foi alterado.';
  end if;
end $$;

lock table public.andamentos, public.classificacao_regras, public.coleta_config, public.coleta_runs,
           public.cumprimentos, public.djen_advogados, public.djen_depre, public.djen_dias, public.djen_link_diag,
           public.eproc_pendentes, public.incidentes, public.partes, public.processos
  in access exclusive mode;

-- ---------------------------------------------------------------------------------------------------
-- 0b. Backup das policies ATUAIS dessas tabelas (schema não exposto pelo PostgREST; só a 1ª execução grava,
--     então guarda sempre o estado de ANTES da FOR-225). Confira o ROLLBACK do cabeçalho contra ele:
--       select * from for225_backup.policies order by tablename, policyname;
-- ---------------------------------------------------------------------------------------------------
create schema if not exists for225_backup;
revoke all on schema for225_backup from public, anon, authenticated;
create table if not exists for225_backup.policies (
  tablename text, policyname text, permissive text, roles text, cmd text, qual text, with_check text,
  backup_em timestamptz not null default now()
);
revoke all on for225_backup.policies from public, anon, authenticated;
insert into for225_backup.policies (tablename, policyname, permissive, roles, cmd, qual, with_check)
select tablename, policyname, permissive, roles::text, cmd, qual, with_check
  from pg_policies
 where schemaname = 'public'
   and tablename in ('andamentos','classificacao_regras','coleta_config','coleta_runs','cumprimentos','djen_advogados',
                     'djen_depre','djen_dias','djen_link_diag','eproc_pendentes','incidentes','partes','processos')
   and not exists (select 1 from for225_backup.policies);

-- ---------------------------------------------------------------------------------------------------
-- 1. Troca das policies (drop da antiga + drop/create da nova → idempotente)
-- ---------------------------------------------------------------------------------------------------
drop policy if exists admin_all_andamentos on public.andamentos;
drop policy if exists andamentos_admin_ou_crawler on public.andamentos;
create policy andamentos_admin_ou_crawler on public.andamentos as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists admin_all_classificacao_regras on public.classificacao_regras;
drop policy if exists classificacao_regras_admin_ou_crawler on public.classificacao_regras;
create policy classificacao_regras_admin_ou_crawler on public.classificacao_regras as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists admin_all_coleta_config on public.coleta_config;
drop policy if exists coleta_config_admin_ou_crawler on public.coleta_config;
create policy coleta_config_admin_ou_crawler on public.coleta_config as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists coleta_runs_authenticated_all on public.coleta_runs;
drop policy if exists coleta_runs_admin_ou_crawler on public.coleta_runs;
create policy coleta_runs_admin_ou_crawler on public.coleta_runs as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists admin_all_cumprimentos on public.cumprimentos;
drop policy if exists cumprimentos_admin_ou_crawler on public.cumprimentos;
create policy cumprimentos_admin_ou_crawler on public.cumprimentos as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists djen_advogados_authenticated_all on public.djen_advogados;
drop policy if exists djen_advogados_admin_ou_crawler on public.djen_advogados;
create policy djen_advogados_admin_ou_crawler on public.djen_advogados as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists djen_depre_authenticated_all on public.djen_depre;
drop policy if exists djen_depre_admin_ou_crawler on public.djen_depre;
create policy djen_depre_admin_ou_crawler on public.djen_depre as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists djen_dias_authenticated_all on public.djen_dias;
drop policy if exists djen_dias_admin_ou_crawler on public.djen_dias;
create policy djen_dias_admin_ou_crawler on public.djen_dias as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists djen_link_diag_authenticated_all on public.djen_link_diag;
drop policy if exists djen_link_diag_admin_ou_crawler on public.djen_link_diag;
create policy djen_link_diag_admin_ou_crawler on public.djen_link_diag as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists eproc_pendentes_authenticated_all on public.eproc_pendentes;
drop policy if exists eproc_pendentes_admin_ou_crawler on public.eproc_pendentes;
create policy eproc_pendentes_admin_ou_crawler on public.eproc_pendentes as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists admin_all_incidentes on public.incidentes;
drop policy if exists incidentes_admin_ou_crawler on public.incidentes;
create policy incidentes_admin_ou_crawler on public.incidentes as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists admin_all_partes on public.partes;
drop policy if exists partes_admin_ou_crawler on public.partes;
create policy partes_admin_ou_crawler on public.partes as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

drop policy if exists admin_all_processos on public.processos;
drop policy if exists processos_admin_ou_crawler on public.processos;
create policy processos_admin_ou_crawler on public.processos as permissive for all to authenticated
  using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()));

-- ---------------------------------------------------------------------------------------------------
-- 2. Auto-checagem (qualquer falha desfaz a transação)
-- ---------------------------------------------------------------------------------------------------
do $$
declare
  v_tabelas text[] := array['andamentos','classificacao_regras','coleta_config','coleta_runs','cumprimentos',
                            'djen_advogados','djen_depre','djen_dias','djen_link_diag','eproc_pendentes',
                            'incidentes','partes','processos'];
  v_t text;
  v_n int;
  v_ok int;
  v_abertas text;
begin
  foreach v_t in array v_tabelas loop
    select count(*),
           count(*) filter (where policyname = v_t || '_admin_ou_crawler'
                              and cmd = 'ALL' and roles = '{authenticated}'::name[] and permissive = 'PERMISSIVE'
                              and qual like '%is_admin_or_crawler()%' and with_check like '%is_admin_or_crawler()%')
      into v_n, v_ok
      from pg_policies where schemaname = 'public' and tablename = v_t;
    if v_n <> 1 or v_ok <> 1 then
      raise exception 'FOR-225: %: esperado 1 policy (%_admin_ou_crawler), achou % (ok=%)', v_t, v_t, v_n, v_ok;
    end if;
    if not (select relrowsecurity from pg_class where oid = ('public.' || v_t)::regclass) then
      raise exception 'FOR-225: % está com RLS desligado', v_t;
    end if;
  end loop;

  -- De propósito o escopo aqui é TODO o schema public (não só as 13): nenhuma policy aberta para login deve sobrar.
  select string_agg(tablename || '.' || policyname, ', ')
    into v_abertas
    from pg_policies
   where schemaname = 'public'
     and ('authenticated' = any(roles) or 'public' = any(roles))
     and (qual = 'true' or with_check = 'true');
  if v_abertas is not null then
    raise exception 'FOR-225: ainda há policy aberta (true) para authenticated/public: %', v_abertas;
  end if;
end $$;

commit;

-- Conferência (o SQL Editor mostra só este resultado): 13 linhas, todas *_admin_ou_crawler.
select tablename, policyname, cmd, roles, qual, with_check
  from pg_policies
 where schemaname = 'public' and policyname like '%\_admin\_ou\_crawler'
 order by tablename;
