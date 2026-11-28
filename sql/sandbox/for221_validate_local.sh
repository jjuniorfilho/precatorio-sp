#!/usr/bin/env bash
#
# FOR-221 — valida, num Postgres local descartável, o revoke de EXECUTE + guards por papel:
#   anon barrado (permission denied), admin OK, crawler OK na fila e barrado na grid, parceiro barrado,
#   service_role OK, pg_cron/SQL Editor (postgres sem JWT) OK, cadeias de trigger intactas,
#   idempotência, detecção de drift, teste pós-aplicação (arquivo 2) e rollback exato.
#
# Carrega as definições VIVAS de produção (sql/sandbox/for221_live_defs.sql, 2026-11-28) de um subconjunto
# representativo (grid plpgsql + helper invoker, sql stable com SET, fila, trigger chains, cron).
#
# Requer PostgreSQL 15+. Uso: sql/sandbox/for221_validate_local.sh
set -euo pipefail

PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@15/bin}"
PORT="${PORT_SANDBOX:-54361}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
[[ -x "$PGBIN/initdb" ]] || { echo "ERRO: initdb não encontrado em $PGBIN (defina PGBIN)"; exit 2; }

cleanup() { "$PGBIN/pg_ctl" -D "$TMP/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

psql_() { "$PGBIN/psql" -h 127.0.0.1 -p "$PORT" -U postgres -q -v ON_ERROR_STOP=1 "$@"; }
val() { psql_ -d sandbox -At -c "$1"; }
falha() { echo "✘ $*" >&2; exit 1; }
ok() { echo "✔ $*"; }
eq() { [[ "$1" == "$2" ]] && ok "$3 ($1)" || falha "$3: esperado '$2', veio '$1'"; }

ANON='{"role":"anon"}'
ADMIN='{"role":"authenticated","sub":"00000000-0000-0000-0000-00000000000a","app_metadata":{"role":"admin"}}'
CRAWLER='{"role":"authenticated","sub":"00000000-0000-0000-0000-00000000000c","app_metadata":{"role":"crawler"}}'
PARCEIRO='{"role":"authenticated","sub":"00000000-0000-0000-0000-00000000000b","app_metadata":{"role":"parceiro"}}'
SERVICE='{"role":"service_role"}'
# try <papel> <claims> <sql> → ok | negado | forbidden | erro <sqlstate>: <msg>
try() { val "select sb.try('$1', '$2', \$q\$$3\$q\$)"; }

"$PGBIN/initdb" -D "$TMP/data" --auth=trust -U postgres >/dev/null
"$PGBIN/pg_ctl" -D "$TMP/data" -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" -l "$TMP/pg.log" -w start >/dev/null
psql_ -c "CREATE DATABASE sandbox" postgres

# ---- Papéis, default privileges e auth.jwt() como no Supabase -------------------------------------
psql_ -d sandbox <<'EOF'
-- gen_random_uuid() é nativo no PG13+ (sem pgcrypto em public, que poluiria o inventário)
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
GRANT anon, authenticated, service_role TO postgres;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
-- igual a prod (pg_default_acl do role postgres no schema public)
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
-- igual a prod: o Supabase também tem default do role postgres no schema storage concedendo anon.
-- A FOR-221 NÃO mexe nele (fora do escopo); a auto-checagem não pode tropeçar nele (bug achado
-- ao aplicar em prod em 2026-11-28: "default privileges ainda concedem EXECUTE a PUBLIC/anon").
CREATE SCHEMA storage;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA storage GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;

CREATE SCHEMA auth;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
-- definição idêntica à de produção (null quando não há claims)
CREATE OR REPLACE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS $function$
  select
    coalesce(
        nullif(current_setting('request.jwt.claim', true), ''),
        nullif(current_setting('request.jwt.claims', true), '')
    )::jsonb
$function$;

-- Utilitário do teste (schema próprio, fora de public: não entra no inventário)
CREATE SCHEMA sb;
CREATE FUNCTION sb.try(p_papel text, p_claims text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_state text; v_msg text;
BEGIN
  PERFORM set_config('request.jwt.claims', p_claims, true);
  PERFORM set_config('role', p_papel, true);
  EXECUTE p_sql;
  PERFORM set_config('role', 'none', true);
  PERFORM set_config('request.jwt.claims', '', true);
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
  RETURN CASE WHEN v_state = '42501' AND v_msg LIKE 'permission denied%' THEN 'negado'
              WHEN v_state = '42501' AND v_msg = 'forbidden' THEN 'forbidden'
              ELSE 'erro ' || v_state || ': ' || v_msg END;
END $$;
EOF

# ---- Tabelas (colunas usadas pelas funções do subconjunto) + RLS como em prod --------------------
psql_ -d sandbox <<'EOF'
CREATE TABLE crawler_queue (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_codigo text NOT NULL, origem text,
  status text NOT NULL DEFAULT 'pendente', scheduled_at timestamptz NOT NULL DEFAULT now(),
  claimed_at timestamptz, claimed_by text, erro text, erro_categoria text,
  created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX crawler_queue_aberto ON crawler_queue (processo_codigo) WHERE status IN ('pendente', 'processando');
CREATE TABLE processos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_codigo text, cnj_normalizado text, ente_esfera text,
  flag_sp boolean NOT NULL DEFAULT true, last_crawled_at timestamptz, next_crawl_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE cumprimentos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), cnj_normalizado text);
CREATE TABLE incidentes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_id uuid REFERENCES processos(id), cumprimento_id uuid,
  numero_depre text, data_oficio_expedido date, oficio_rejeitado boolean, segredo_justica boolean,
  qtd_partes_ativas integer, tipo_previsto text, fase text, macrofase text, status text, valor_depre bigint,
  valor_acao bigint, elegivel boolean, fase_desde date, ano_oc integer, em_cumprimento_real boolean, cessao_credito boolean
);
CREATE TABLE partes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), incidente_id uuid, processo_id uuid, papel text, nome text,
  documento text, advogado_nome text, oab_normalizada text, updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE djen_depre (cnj_normalizado text PRIMARY KEY, ficha_crawled_at timestamptz, acordo_homologado boolean);
CREATE TABLE precatorios (processo_depre text, saldo_depre bigint);
CREATE TABLE coleta_config (rotina text PRIMARY KEY, enabled boolean NOT NULL DEFAULT true, params jsonb,
                            updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE leads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_depre text, email text,
  lgpd_consent boolean NOT NULL DEFAULT false, origem text, criado_por uuid, documento text, relacao text,
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE MATERIALIZED VIEW mv_partes_passivas_mais_comuns AS
  SELECT pp.nome, count(DISTINCT pp.processo_id) AS n_processos
    FROM partes pp JOIN processos p ON p.id = pp.processo_id
   WHERE pp.papel = 'passiva' AND pp.nome IS NOT NULL AND p.flag_sp
   GROUP BY pp.nome;
CREATE UNIQUE INDEX idx_mv_partes_passivas_mais_comuns_nome ON mv_partes_passivas_mais_comuns (nome);

ALTER TABLE processos ENABLE ROW LEVEL SECURITY;
ALTER TABLE incidentes ENABLE ROW LEVEL SECURITY;
ALTER TABLE partes ENABLE ROW LEVEL SECURITY;
ALTER TABLE leads ENABLE ROW LEVEL SECURITY;
CREATE POLICY admin_all_processos ON processos FOR ALL TO authenticated USING (true) WITH CHECK (true);
CREATE POLICY admin_all_incidentes ON incidentes FOR ALL TO authenticated USING (true) WITH CHECK (true);
CREATE POLICY admin_all_partes ON partes FOR ALL TO authenticated USING (true) WITH CHECK (true);
CREATE POLICY anon_insert_leads ON leads FOR INSERT TO anon
  WITH CHECK ((lgpd_consent = true) AND (origem IS DISTINCT FROM 'avulso'::text) AND (criado_por IS NULL)
              AND (documento IS NULL) AND (email IS NOT NULL) AND (relacao IS NOT NULL));
CREATE POLICY leads_admin_only ON leads FOR ALL TO authenticated
  USING (((auth.jwt() -> 'app_metadata') ->> 'role') = 'admin')
  WITH CHECK (((auth.jwt() -> 'app_metadata') ->> 'role') = 'admin');
EOF
ok "schema mínimo (papéis/default ACL/auth.jwt idênticos a prod; RLS de processos/incidentes/partes/leads)"

psql_ -d sandbox -f "$ROOT/sql/sandbox/for221_live_defs.sql" >/dev/null
psql_ -d sandbox <<'EOF'
CREATE TRIGGER leads_updated_at BEFORE UPDATE ON public.leads FOR EACH ROW EXECUTE FUNCTION update_updated_at();
CREATE TRIGGER trg_leads_enfileira_crawler AFTER INSERT OR UPDATE OF processo_depre ON public.leads FOR EACH ROW EXECUTE FUNCTION trg_leads_enfileira_crawler();
CREATE TRIGGER processos_updated_at BEFORE UPDATE ON public.processos FOR EACH ROW EXECUTE FUNCTION update_updated_at();
CREATE TRIGGER partes_qtd_del AFTER DELETE ON public.partes REFERENCING OLD TABLE AS old_rows FOR EACH STATEMENT EXECUTE FUNCTION trg_partes_qtd_del();
CREATE TRIGGER partes_qtd_ins AFTER INSERT ON public.partes REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION trg_partes_qtd_ins();
CREATE TRIGGER partes_qtd_upd AFTER UPDATE ON public.partes REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION trg_partes_qtd_upd();
CREATE TRIGGER partes_updated_at BEFORE UPDATE ON public.partes FOR EACH ROW EXECUTE FUNCTION update_updated_at();
-- Casos-limite SINTÉTICOS (nomes classificados que não estão no subconjunto vivo): corpo plpgsql com código na
-- mesma linha do BEGIN e corpo sql sem quebra de linha inicial. Provam que o marcador do guard não engole código.
CREATE FUNCTION public.requeue_failed(p_origem text) RETURNS integer LANGUAGE plpgsql SECURITY DEFINER
  SET search_path = public AS $f$BEGIN RETURN 7; END$f$;
CREATE FUNCTION public.djen_dias_recentes(p_limit integer) RETURNS integer LANGUAGE sql SECURITY DEFINER
  SET search_path = public AS $f$select 7$f$;
-- ACLs explícitas iguais às de prod nas que já estavam fechadas / sem PUBLIC
REVOKE ALL ON FUNCTION public.claim_crawler_jobs(integer, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.skip_crawler_job(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.recalcula_qtd_partes_ativas(uuid[]) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.enfileirar_processos_lead(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trg_leads_enfileira_crawler() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.crawler_status_quadro() FROM PUBLIC;

-- fixture
INSERT INTO processos (id, processo_codigo) VALUES ('11111111-1111-1111-1111-111111111111', 'P1');
INSERT INTO incidentes (id, processo_id) VALUES ('22222222-2222-2222-2222-222222222222', '11111111-1111-1111-1111-111111111111');
INSERT INTO coleta_config (rotina, enabled) VALUES ('caderno_dje', true);
INSERT INTO crawler_queue (processo_codigo, origem) VALUES ('1000001-00.2025.8.26.0100', 'manual');

-- snapshot pré-apply (p/ comparar com o rollback)
CREATE TABLE sb.pre AS
  SELECT p.oid::regprocedure::text AS fn, p.prosrc,
         (SELECT array_agg(x::text ORDER BY x::text) FROM unnest(coalesce(p.proacl, acldefault('f', p.proowner))) x) AS acl
    FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.prokind = 'f';
CREATE TABLE sb.pre_defacl AS SELECT defaclnamespace, defaclacl::text AS acl FROM pg_default_acl
  WHERE defaclrole = 'postgres'::regrole AND defaclobjtype = 'f';
EOF
eq "$(val "select count(*) from pg_proc where pronamespace='public'::regnamespace and prokind='f'")" "19" "definições carregadas (17 vivas + 2 casos-limite sintéticos)"

# ---- Antes: o bug -----------------------------------------------------------------------------------
echo "--- antes da FOR-221"
eq "$(try anon "$ANON" "select public.contar_processos_incidente(p_q => '00')")" "ok" "BUG reproduzido: anon executa contar_processos_incidente"
eq "$(try anon "$ANON" "select public.coleta_config_set_enabled('caderno_dje', true)")" "ok" "BUG reproduzido: anon liga/desliga rotina de coleta"

# ---- Drift: função não classificada aborta tudo ---------------------------------------------------
psql_ -d sandbox -c "CREATE FUNCTION public.fn_nao_classificada() RETURNS int LANGUAGE sql AS 'select 1'"
if out=$(PGOPTIONS='-c for221.sandbox=on' psql_ -d sandbox -f "$ROOT/sql/2026-11-28_for221_1_revoke_e_guards.sql" 2>&1); then
  falha "apply deveria falhar com função não classificada"
fi
grep -q "fora da classificação" <<<"$out" || falha "mensagem de drift ausente: $out"
eq "$(try anon "$ANON" "select public.contar_processos_incidente(p_q => '00')")" "ok" "drift: transação desfeita (nada mudou)"
eq "$(val "select count(*) from pg_proc where proname='is_admin'")" "0" "drift: helpers também desfeitos"
psql_ -d sandbox -c "DROP FUNCTION public.fn_nao_classificada()"
ok "drift detectado e abortado: $(grep -o 'fora da classificação[^.]*' <<<"$out" | head -1)"

# ---- View que chama função a fechar: EXECUTE seria checado contra quem consulta → apply aborta ---
psql_ -d sandbox -c "CREATE VIEW public.v_usa_where AS SELECT public._where_processo_incidente(null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null) AS w"
if out=$(PGOPTIONS='-c for221.sandbox=on' psql_ -d sandbox -f "$ROOT/sql/2026-11-28_for221_1_revoke_e_guards.sql" 2>&1); then
  falha "apply deveria abortar com view dependente de função a fechar"
fi
grep -q "usada por view/policy/default/índice" <<<"$out" || falha "mensagem de dependência ausente: $out"
psql_ -d sandbox -c "DROP VIEW public.v_usa_where"
ok "view que usa função a fechar detectada e apply abortado"

# ---- Apply (2x = idempotência) -------------------------------------------------------------------
echo "--- apply"
PGOPTIONS='-c for221.sandbox=on' psql_ -d sandbox -f "$ROOT/sql/2026-11-28_for221_1_revoke_e_guards.sql" 2>&1 | grep -E "NOTICE|ERRO|ERROR" || true
PGOPTIONS='-c for221.sandbox=on' psql_ -d sandbox -f "$ROOT/sql/2026-11-28_for221_1_revoke_e_guards.sql" >/dev/null 2>&1 || falha "2º apply falhou"
ok "aplicado 2x sem erro (idempotente)"
eq "$(val "select (length(prosrc)-length(replace(prosrc,'FOR-221 guard','')))/length('FOR-221 guard') from pg_proc where proname='contar_processos_incidente'")" "1" "guard injetado 1 vez só (contar_processos_incidente)"
eq "$(val "select count(*) from for221_backup.funcoes where position('FOR-221 guard' in prosrc) > 0")" "0" "backup guarda a versão SEM guard mesmo após 2º apply"
eq "$(val "select count(*) from for221_backup.classificacao")" "113" "classificação: 108 nomes (110 funções; _where_processo_incidente tem 3 overloads) + 5 helpers"
eq "$(val "select string_agg(classe||'='||n, ',' order by classe) from (select classe, count(*) n from for221_backup.classificacao group by 1) x")" "admin=27,fechada=54,helper=5,worker=27" "classificação por nome 27/27/54"

echo "--- corpo após guard (diff em relação à definição viva)"
val "select prosrc from pg_proc where proname='crawler_status_quadro'" | head -3
val "select prosrc from pg_proc where proname='contar_processos_incidente'" | sed -n '1,8p'
eq "$(val "select (select prosrc from pg_proc where proname='contar_processos_incidente') = replace((select prosrc from for221_backup.funcoes where assinatura like 'contar_processos_incidente(%'), E'begin\n', E'begin\n  perform public.assert_admin(); /* FOR-221 guard */\n')")" "t" "contar_processos_incidente: única mudança é a linha do guard (SQL dinâmico intacto)"
eq "$(val "select proconfig::text from pg_proc where proname='crawler_status_quadro'")" "{search_path=public,statement_timeout=60s}" "crawler_status_quadro mantém SET search_path/statement_timeout"
eq "$(val "select provolatile::text||prosecdef::text from pg_proc where proname='crawler_status_quadro'")" "strue" "crawler_status_quadro mantém STABLE SECURITY DEFINER"

# ---- anon -----------------------------------------------------------------------------------------
echo "--- anon"
for sql in "select public.contar_processos_incidente(p_q => '00')" \
           "select public.coleta_config_set_enabled('caderno_dje', false)" \
           "select public.crawler_status_quadro()" \
           "select count(*) from public.claim_crawler_jobs(1)" \
           "select public.enqueue_crawler_job('X', 'manual')" \
           "select public.refresh_mv_partes_passivas_mais_comuns()" \
           "select public._where_processo_incidente(null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null)" \
           "select public.is_admin()" "select public.assert_admin()"; do
  eq "$(try anon "$ANON" "$sql")" "negado" "anon: ${sql:7:60}"
done
eq "$(val "select count(*) from pg_proc p where pronamespace='public'::regnamespace and has_function_privilege('anon', p.oid, 'execute')")" "0" "anon: 0 funções de public executáveis"

# ---- admin ----------------------------------------------------------------------------------------
echo "--- admin"
eq "$(try authenticated "$ADMIN" "select public.contar_processos_incidente(p_q => '00')")" "ok" "admin: grid (contar, p_q curto)"
eq "$(try authenticated "$ADMIN" "do \$d\$ begin if public.contar_processos_incidente() <> 1 then raise exception 'x'; end if; end \$d\$")" "ok" "admin: contar_processos_incidente() = 1 executando como authenticated"
eq "$(try authenticated "$ADMIN" "select public.coleta_config_set_enabled('caderno_dje', false)")" "ok" "admin: coleta_config_set_enabled"
eq "$(val "select enabled from coleta_config where rotina='caderno_dje'")" "f" "admin: escrita efetivada"
eq "$(try authenticated "$ADMIN" "select count(*) from public.coleta_config_listar()")" "ok" "admin: coleta_config_listar (sql)"
eq "$(try authenticated "$ADMIN" "select count(*) from public.partes_passivas_mais_comuns(5)")" "ok" "admin: partes_passivas_mais_comuns (sql)"
eq "$(try authenticated "$ADMIN" "select public.crawler_status_quadro()")" "ok" "admin: crawler_status_quadro"
eq "$(try authenticated "$ADMIN" "select public.refresh_mv_partes_passivas_mais_comuns()")" "negado" "admin: refresh_mv (só cron) negado"
eq "$(val "select sb.try('authenticated', '$ADMIN', 'do \$d\$ begin if public.requeue_failed(null) <> 7 or public.djen_dias_recentes(1) <> 7 then raise exception ''x''; end if; end \$d\$')")" "ok" "admin: casos-limite (código na linha do BEGIN / sql sem quebra) continuam retornando 7"
eq "$(try authenticated "$CRAWLER" "select public.requeue_failed(null)")$(try authenticated "$CRAWLER" "select public.djen_dias_recentes(1)")" "forbiddenforbidden" "crawler: casos-limite barrados pelo guard"
val "select prosrc from pg_proc where proname in ('requeue_failed','djen_dias_recentes') order by proname" | sed 's/^/    | /'

# ---- crawler --------------------------------------------------------------------------------------
echo "--- crawler"
eq "$(try authenticated "$CRAWLER" "do \$d\$ begin if (select count(*) from public.claim_crawler_jobs(1, null, 'w1')) <> 1 then raise exception 'nao reivindicou'; end if; end \$d\$")" "ok" "crawler: claim_crawler_jobs reivindica 1 job"
JOB=$(val "select id from crawler_queue where claimed_by='w1'")
eq "$(try authenticated "$CRAWLER" "select public.skip_crawler_job('$JOB', 'teste')")" "ok" "crawler: skip_crawler_job (sql)"
eq "$(val "select status from crawler_queue where id='$JOB'")" "segredo_justica" "crawler: skip efetivado"
eq "$(try authenticated "$CRAWLER" "select public.enqueue_crawler_job('2000002-00.2025.8.26.0100', 'manual')")" "ok" "crawler: enqueue_crawler_job"
eq "$(try authenticated "$CRAWLER" "select public.crawler_status_quadro()")" "ok" "crawler: crawler_status_quadro (status-quadro.mjs)"
eq "$(try authenticated "$CRAWLER" "select public.contar_processos_incidente(p_q => '00')")" "forbidden" "crawler: grid contar → 42501 forbidden"
eq "$(try authenticated "$CRAWLER" "select public.coleta_config_set_enabled('caderno_dje', true)")" "forbidden" "crawler: coleta_config_set_enabled → forbidden"
eq "$(try authenticated "$CRAWLER" "select count(*) from public.partes_passivas_mais_comuns(5)")" "forbidden" "crawler: partes_passivas_mais_comuns (sql) → forbidden"
eq "$(try authenticated "$CRAWLER" "select public.refresh_mv_partes_passivas_mais_comuns()")" "negado" "crawler: refresh_mv → negado"

# ---- parceiro / login sem papel ------------------------------------------------------------------
echo "--- parceiro e login sem papel"
eq "$(try authenticated "$PARCEIRO" "select public.contar_processos_incidente(p_q => '00')")" "forbidden" "parceiro: grid → forbidden (FOR-220 libera)"
eq "$(try authenticated "$PARCEIRO" "select count(*) from public.claim_crawler_jobs(1)")" "forbidden" "parceiro: fila → forbidden"
eq "$(try authenticated "$PARCEIRO" "select public.recalcula_qtd_partes_ativas(array[]::uuid[])")" "forbidden" "parceiro: recalcula_qtd_partes_ativas direto → forbidden"
eq "$(try authenticated '{"role":"authenticated"}' "select public.crawler_status_quadro()")" "forbidden" "login sem app_metadata.role → forbidden"

# ---- service_role e postgres sem JWT -------------------------------------------------------------
echo "--- service_role (edge functions) e postgres sem JWT (pg_cron / SQL Editor)"
eq "$(try service_role "$SERVICE" "select public.enqueue_crawler_job('3000003-00.2025.8.26.0100', 'manual')")" "ok" "service_role: enqueue_crawler_job (buscar-precatorio/ingest-djen)"
eq "$(try service_role "$SERVICE" "select public.contar_processos_incidente(p_q => '00')")" "ok" "service_role: grid"
eq "$(try service_role "$SERVICE" "select public.refresh_mv_partes_passivas_mais_comuns()")" "ok" "service_role: função fechada (mantém EXECUTE)"
eq "$(val "select 'ok' from (select public.refresh_mv_partes_passivas_mais_comuns()) x")" "ok" "postgres sem JWT (pg_cron): refresh_mv executa"
eq "$(val "select public.contar_processos_incidente(p_q => '00')")" "0" "postgres sem JWT: RPC com guard executa (is_internal_call)"
eq "$(val "select public.is_internal_call()")" "t" "postgres sem JWT: is_internal_call() = true"

# ---- cadeias de trigger ---------------------------------------------------------------------------
echo "--- triggers"
eq "$(try anon "$ANON" "insert into public.leads (email, lgpd_consent, relacao, processo_depre) values ('a@b.c', true, 'titular', '0001234-56.2025.8.26.0500')")" "ok" "anon INSERT leads (policy anon_insert_leads)"
eq "$(val "select count(*) from crawler_queue where processo_codigo='0001234-56.2025.8.26.0500'")" "1" "lead público → trigger → enfileirar_processos_lead → enqueue_crawler_job (guard deixou passar: pg_trigger_depth)"
eq "$(try authenticated "$CRAWLER" "insert into public.partes (incidente_id, processo_id, papel, nome) values ('22222222-2222-2222-2222-222222222222', '11111111-1111-1111-1111-111111111111', 'ativa', 'FULANO')")" "ok" "crawler INSERT partes"
eq "$(val "select qtd_partes_ativas from incidentes where id='22222222-2222-2222-2222-222222222222'")" "1" "trg_partes_qtd_ins (INVOKER, revogado) → recalcula_qtd_partes_ativas (guard) recalculou"
eq "$(try authenticated "$CRAWLER" "update public.partes set nome = 'BELTRANO' where nome = 'FULANO'")" "ok" "crawler UPDATE partes (trg_partes_qtd_upd + update_updated_at)"
eq "$(try authenticated "$CRAWLER" "delete from public.partes where nome = 'BELTRANO'")" "ok" "crawler DELETE partes"
eq "$(val "select qtd_partes_ativas from incidentes where id='22222222-2222-2222-2222-222222222222'")" "0" "trg_partes_qtd_del recalculou"
before=$(val "select updated_at from processos where processo_codigo='P1'")
eq "$(try authenticated "$CRAWLER" "update public.processos set ente_esfera = 'estadual' where processo_codigo = 'P1'")" "ok" "crawler UPDATE processos"
after=$(val "select updated_at from processos where processo_codigo='P1'")
[[ "$before" != "$after" ]] && ok "update_updated_at (sem EXECUTE p/ authenticated) ainda dispara" || falha "updated_at não mudou"
eq "$(val "select has_function_privilege('authenticated', 'public.update_updated_at()', 'execute')")" "f" "authenticated sem EXECUTE em update_updated_at"
eq "$(val "select count(*) from pg_proc p where pronamespace='public'::regnamespace and has_function_privilege('authenticated', p.oid, 'execute')")" "13" "authenticated executa só 13 no sandbox (11 com guard presentes + is_admin + is_admin_or_crawler)"

# ---- default privileges: função nova nasce fechada -----------------------------------------------
psql_ -d sandbox -c "CREATE FUNCTION public.fn_nova_pos_for221() RETURNS int LANGUAGE sql AS 'select 1'"
eq "$(val "select has_function_privilege('anon','public.fn_nova_pos_for221()','execute')::text || has_function_privilege('authenticated','public.fn_nova_pos_for221()','execute')::text || has_function_privilege('service_role','public.fn_nova_pos_for221()','execute')::text")" "falsetruetrue" "função nova: sem anon/PUBLIC; com authenticated e service_role"
psql_ -d sandbox -c "DROP FUNCTION public.fn_nova_pos_for221()"

# ---- Teste pós-aplicação (arquivo 2, o mesmo que vai pro SQL Editor) ----------------------------
echo "--- sql/2026-11-28_for221_2_teste_pos_aplicacao.sql"
out=$(psql_ -d sandbox -f "$ROOT/sql/2026-11-28_for221_2_teste_pos_aplicacao.sql" 2>&1 || true)
echo "$out" | sed -n '/FOR-221 TESTE/,$p'
grep -q "FOR-221 TESTE: 0 falha(s)" <<<"$out" || falha "teste pós-aplicação reportou falhas"
ok "teste pós-aplicação: 0 falhas"

# ---- Rollback -------------------------------------------------------------------------------------
echo "--- rollback"
# simula hotfix/FOR-222 DEPOIS da FOR-221: função com guard alterada (RETURN 8). O rollback não pode desfazer o hotfix.
psql_ -d sandbox <<'SQL'
CREATE OR REPLACE FUNCTION public.requeue_failed(p_origem text) RETURNS integer LANGUAGE plpgsql SECURITY DEFINER
  SET search_path = public AS $f$BEGIN
  perform public.assert_admin(); /* FOR-221 guard */ RETURN 8; END$f$;
SQL
rb=$(psql_ -d sandbox -At -f "$ROOT/sql/2026-11-28_for221_9_rollback.sql" 2>&1)
eq "$(grep -v NOTICE <<<"$rb" | grep -v '^[[:space:]]*$' | tr '\n' ' ' | sed 's/ *$//')" "requeue_failed(text)" "rollback: conferência do arquivo 9 só aponta a função alterada depois da FOR-221"
grep -q "requeue_failed(text) foi alterada depois da FOR-221" <<<"$rb" && ok "rollback: avisou que manteve o hotfix" || falha "rollback sem NOTICE do hotfix: $rb"
eq "$(val "select public.requeue_failed(null)")" "8" "rollback: hotfix preservado (RETURN 8)"
eq "$(val "select position('FOR-221' in prosrc) from pg_proc where proname='requeue_failed'")" "0" "rollback: hotfix sem o guard"
eq "$(val "select count(*) from sb.pre a full join (select p.oid::regprocedure::text fn, p.prosrc, (select array_agg(x::text order by x::text) from unnest(coalesce(p.proacl, acldefault('f', p.proowner))) x) acl from pg_proc p where pronamespace='public'::regnamespace and prokind='f') b using (fn) where fn <> 'requeue_failed(text)' and (a.prosrc is distinct from b.prosrc or a.acl is distinct from b.acl)")" "0" "rollback: prosrc e ACL idênticos ao pré-apply (todas exceto a do hotfix)"
eq "$(val "select count(*) from (select defaclnamespace, defaclacl::text acl from pg_default_acl where defaclrole='postgres'::regrole and defaclobjtype='f' except select * from sb.pre_defacl) x")$(val "select count(*) from (select * from sb.pre_defacl except select defaclnamespace, defaclacl::text from pg_default_acl where defaclrole='postgres'::regrole and defaclobjtype='f') x")" "00" "rollback: default privileges como antes"
eq "$(val "select count(*) from pg_proc where proname in ('is_admin','is_admin_or_crawler','is_internal_call','assert_admin','assert_admin_or_crawler')")" "0" "rollback: helpers removidos"
eq "$(try anon "$ANON" "select public.contar_processos_incidente(p_q => '00')")" "ok" "rollback: comportamento antigo de volta (anon executa)"

# ---- Reaplicar após rollback ---------------------------------------------------------------------
PGOPTIONS='-c for221.sandbox=on' psql_ -d sandbox -f "$ROOT/sql/2026-11-28_for221_1_revoke_e_guards.sql" >/dev/null 2>&1 || falha "reapply após rollback falhou"
eq "$(try anon "$ANON" "select public.contar_processos_incidente(p_q => '00')")" "negado" "reapply após rollback: anon barrado de novo"
eq "$(try authenticated "$CRAWLER" "select public.contar_processos_incidente(p_q => '00')")" "forbidden" "reapply após rollback: guard de volta"

echo
echo "TODOS OS CENÁRIOS PASSARAM"
