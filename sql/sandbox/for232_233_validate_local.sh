#!/usr/bin/env bash
#
# FOR-232 / FOR-233 (FOR-220 · Módulo Carteira) — valida num Postgres local descartável:
#   sql/2026-11-29_for232_233_1_desativacao_imediata.sql      (helpers de papel negam conta desativada)
#   sql/2026-11-29_for232_233_2_carteira_obter_e_marcas.sql   (carteira_obter, carteira_marcas_de)
#   sql/2026-11-29_for232_233_teste_pos_aplicacao.sql
#   + testes existentes afetados: for221_2 (varre as RPCs novas pela classificação) e for225 (RLS das 13 tabelas)
#
# Ordem de produção reproduzida com os ARQUIVOS REAIS: definições vivas da FOR-226 → FOR-221 (modo sandbox) →
# FOR-225 → FOR-222 SQL 1 e 2 → FOR-226 SQL 3 e 4 → FOR-229 SQL 1 → arquivos desta issue.
#
# Cobre: pré-requisitos e drift; idempotência; papéis com conta ativa/desativada/reativada; RLS; InitPlan
# (EXPLAIN) e nº de chamadas do helper novo por statement (pg_stat_get_xact_function_calls); FOR-233 (dono, admin
# alheio, parceiro alheio, inexistente, lote, equivalência com carteira_marcas/carteira_listar); teste pós-aplicação
# (e controle negativo); reaplicação do for220_3; ROLLBACK extraído do cabeçalho; reaplicação.
#
# NÃO toca produção. Requer PostgreSQL 15+. Uso: sql/sandbox/for232_233_validate_local.sh
set -euo pipefail

PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@15/bin}"
PORT="${PORT_SANDBOX:-54366}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIVE="$ROOT/sql/sandbox/for226_live_defs"
SQL221_1="$ROOT/sql/2026-11-28_for221_1_revoke_e_guards.sql"
SQL221_2="$ROOT/sql/2026-11-28_for221_2_teste_pos_aplicacao.sql"
SQL225="$ROOT/sql/2026-11-28_for225_rls_admin_ou_crawler.sql"
SQL225_T="$ROOT/sql/2026-11-28_for225_teste_pos_aplicacao.sql"
SQL222_1="$ROOT/sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql"
SQL222_2="$ROOT/sql/2026-11-28_for220_2_carteiras_rpcs.sql"
SQL226_3="$ROOT/sql/2026-11-28_for220_3_grid_p_carteira_id.sql"
SQL226_4="$ROOT/sql/2026-11-28_for220_4_merges_repontam_carteira.sql"
SQL229_1="$ROOT/sql/2026-11-29_for229_1_carteira_data.sql"
SQL1="$ROOT/sql/2026-11-29_for232_233_1_desativacao_imediata.sql"
SQL2="$ROOT/sql/2026-11-29_for232_233_2_carteira_obter_e_marcas.sql"
TESTE="$ROOT/sql/2026-11-29_for232_233_teste_pos_aplicacao.sql"
TMP="$(mktemp -d)"
[[ -x "$PGBIN/initdb" ]] || { echo "ERRO: initdb não encontrado em $PGBIN (defina PGBIN)"; exit 2; }

cleanup() { "$PGBIN/pg_ctl" -D "$TMP/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

psql_() { "$PGBIN/psql" -h 127.0.0.1 -p "$PORT" -U postgres -q -v ON_ERROR_STOP=1 "$@"; }
val() { psql_ -d sandbox -At -c "$1"; }
falha() { echo "✘ $*" >&2; exit 1; }
ok() { echo "✔ $*"; }
eq() { [[ "$1" == "$2" ]] && ok "$3 ($1)" || falha "$3: esperado '$2', veio '$1'"; }
contem() { [[ "$1" == *"$2"* ]] && ok "$3" || falha "$3: esperado conter '$2', veio '$1'"; }
rollback_de() { sed -n '/^-- ROLLBACK-BEGIN$/,/^-- ROLLBACK-END$/p' "$1" | sed '1d;$d' | sed 's/^-- //'; }
# roda um teste "DO que termina em RAISE" e exige 0 falhas
teste_ok() {  # <arquivo> <prefixo do relatório> <descrição>
  local out; out=$(psql_ -d sandbox -f "$1" 2>&1 || true)
  grep -q "$2: 0 falha(s)" <<<"$out" || { echo "$out"; falha "$3 reportou falhas"; }
  ok "$3: $(grep -o "$2: [0-9]* falha(s), [0-9]* ok" <<<"$out")"
}

U_ADMIN=00000000-0000-0000-0000-0000000000a1
U_B=00000000-0000-0000-0000-0000000000b1      # parceiro B (dono)
U_C=00000000-0000-0000-0000-0000000000c1      # parceiro C (outro dono)
U_CRAWL=00000000-0000-0000-0000-0000000000e1
U_X=00000000-0000-0000-0000-0000000000f1      # conta que será desativada (testada com cada papel)
claims() { printf '{"sub":"%s","role":"authenticated","app_metadata":{"role":"%s"}}' "$1" "$2"; }
ADMIN="$(claims $U_ADMIN admin)"
PB="$(claims $U_B parceiro)"
PC="$(claims $U_C parceiro)"
CRAWLER="$(claims $U_CRAWL crawler)"
XA="$(claims $U_X admin)"; XC="$(claims $U_X crawler)"; XP="$(claims $U_X parceiro)"
SEMP='{"sub":"00000000-0000-0000-0000-0000000000d1","role":"authenticated","app_metadata":{"provider":"email"}}'
ANON='{"role":"anon"}'
SERVICE='{"role":"service_role"}'
try() { val "select sb.try('$1', '$2', \$q\$$3\$q\$)"; }
como() { psql_ -d sandbox -At -c "begin" -c "set local role authenticated" -c "set local request.jwt.claims = '$1'" -c "$2" -c "commit"; }
ban() { psql_ -d sandbox -c "update auth.users set banned_until = $2 where id = '$1'"; }

"$PGBIN/initdb" -D "$TMP/data" --auth=trust -U postgres >/dev/null
"$PGBIN/pg_ctl" -D "$TMP/data" -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c track_functions=all" -l "$TMP/pg.log" -w start >/dev/null
psql_ -c "CREATE DATABASE sandbox" postgres

# =====================================================================================================
# Papéis, default privileges (public e storage), auth.* como no Supabase; tabelas da grid e das 13 da FOR-225
# =====================================================================================================
psql_ -d sandbox <<'EOF'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
GRANT anon, authenticated, service_role TO postgres;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
-- igual a prod: default do role postgres no schema storage concedendo anon (a FOR-221 não mexe nele)
CREATE SCHEMA storage;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA storage GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;

CREATE SCHEMA auth;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS $function$
  select coalesce(nullif(current_setting('request.jwt.claim', true), ''),
                  nullif(current_setting('request.jwt.claims', true), ''))::jsonb
$function$;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $function$
  select coalesce(nullif(current_setting('request.jwt.claim.sub', true), ''),
                  (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub'))::uuid
$function$;
-- auth.users com as colunas que o Supabase tem e que importam aqui (banned_until é a do ban)
CREATE TABLE auth.users (id uuid PRIMARY KEY, email text, raw_app_meta_data jsonb DEFAULT '{}',
                         banned_until timestamptz, is_sso_user boolean NOT NULL DEFAULT false);
INSERT INTO auth.users (id, email, raw_app_meta_data) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'admin@x',    '{"role":"admin"}'),
  ('00000000-0000-0000-0000-0000000000b1', 'b@x',        '{"role":"parceiro"}'),
  ('00000000-0000-0000-0000-0000000000c1', 'c@x',        '{"role":"parceiro"}'),
  ('00000000-0000-0000-0000-0000000000e1', 'crawler@x',  '{"role":"crawler"}'),
  ('00000000-0000-0000-0000-0000000000f1', 'x@x',        '{"role":"parceiro"}');

CREATE SCHEMA sb;   -- utilitários de teste (fora de public: não entram em inventário/classificação)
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
              WHEN v_state = '42501' AND v_msg LIKE 'new row violates row-level security%' THEN 'negado_rls'
              ELSE 'erro ' || v_state || ': ' || v_msg END;
END $$;

CREATE TABLE public.processos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_codigo text NOT NULL UNIQUE, cnj text, cnj_normalizado text,
  ente_nome text, ente_esfera text, flag_sp boolean NOT NULL DEFAULT true, last_crawled_at timestamptz, tribunal text
);
CREATE TABLE public.cumprimentos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_id uuid REFERENCES public.processos(id),
  processo_codigo text NOT NULL UNIQUE, cnj text, cnj_normalizado text
);
CREATE TABLE public.incidentes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_id uuid NOT NULL REFERENCES public.processos(id),
  processo_codigo text NOT NULL UNIQUE, cumprimento_id uuid REFERENCES public.cumprimentos(id), cnj text,
  numero_incidente text, numero_depre text, valor_acao bigint, valor_depre bigint, fase text, fase_desde date,
  status text, tipo_previsto text, macrofase text, elegivel boolean, possivelmente_pago boolean,
  ordem_cronologica boolean, tramitacao_prioritaria boolean, ano_oc integer, data_base date, cessao_credito boolean,
  qtd_partes_ativas integer, data_oficio_expedido date, oficio_rejeitado boolean, data_oficio_rejeitado date,
  data_oficio_deferido date, segredo_justica boolean, em_cumprimento_real boolean
);
CREATE INDEX ON public.incidentes (processo_id);
CREATE TABLE public.partes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), incidente_id uuid, processo_id uuid, papel text, nome text,
  advogado_nome text, oab text, oab_normalizada text
);
CREATE TABLE public.andamentos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), incidente_id uuid, data date, descricao text);
CREATE TABLE public.precatorios (processo_depre text, saldo_depre bigint);
CREATE TABLE public.precatorios_pagamentos (processo_depre text, valor numeric);
CREATE TABLE public.djen_depre (cnj_normalizado text PRIMARY KEY, titular_nome text, titular_documento text, acordo_homologado boolean);
CREATE TABLE public.crawler_queue (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_codigo text, status text, updated_at timestamptz DEFAULT now());
CREATE MATERIALIZED VIEW public.mv_partes_passivas_mais_comuns AS
  SELECT pp.nome, count(DISTINCT pp.processo_id) AS n_processos
    FROM public.partes pp JOIN public.processos p ON p.id = pp.processo_id
   WHERE pp.papel = 'passiva' AND pp.nome IS NOT NULL AND p.flag_sp
   GROUP BY pp.nome;
-- as outras 7 tabelas da FOR-225 (coleta_runs com as colunas reais: o teste da FOR-225 escreve nela)
CREATE TABLE public.coleta_runs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), rotina text NOT NULL DEFAULT 'x', started_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz, status text NOT NULL DEFAULT 'running'
    CHECK (status = ANY (ARRAY['running','sucesso','erro','erro_parcial'])),
  itens_ok integer NOT NULL DEFAULT 0, itens_erro integer NOT NULL DEFAULT 0, duracao_ms integer, detalhe jsonb,
  created_at timestamptz DEFAULT now());
CREATE TABLE public.classificacao_regras (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), c text);
CREATE TABLE public.coleta_config (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), c text);
CREATE TABLE public.djen_advogados (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), c text);
CREATE TABLE public.djen_dias (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), c text);
CREATE TABLE public.djen_link_diag (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), c text);
CREATE TABLE public.eproc_pendentes (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), c text);
-- RLS + policies abertas de ANTES da FOR-225 (o arquivo real da FOR-225 troca por *_admin_ou_crawler)
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY array['andamentos','classificacao_regras','coleta_config','coleta_runs','cumprimentos',
                           'djen_advogados','djen_depre','djen_dias','djen_link_diag','eproc_pendentes',
                           'incidentes','partes','processos'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    -- nomes de produção (pg_policies 2026-11-28): admin_all_<t> ou <t>_authenticated_all
    EXECUTE format('CREATE POLICY %I ON public.%I AS PERMISSIVE FOR ALL TO authenticated USING (true) WITH CHECK (true)',
                   CASE WHEN t IN ('coleta_runs','djen_advogados','djen_depre','djen_dias','djen_link_diag','eproc_pendentes')
                        THEN t || '_authenticated_all' ELSE 'admin_all_' || t END, t);
  END LOOP;
END $$;
EOF
ok "schema mínimo (papéis, default ACL de public e storage, auth.* com banned_until, 13 tabelas da FOR-225)"

# =====================================================================================================
# Cadeia real até o estado de produção de 2026-11-29
# =====================================================================================================
for f in _where_processo_incidente_21 buscar_processos_incidente contar_processos_incidente \
         partes_passivas_mais_comuns partes_passivas_buscar merge_legado_processo \
         merge_legado_processo_para_cumprimento merge_legado_cumprimento_para_principal merge_legado_incidente; do
  { echo "set check_function_bodies = off;"; cat "$LIVE/$f.sql"; echo ";"; } | psql_ -d sandbox >/dev/null
done
PGOPTIONS='-c for221.sandbox=on' psql_ -d sandbox -f "$SQL221_1" >/dev/null 2>&1 || falha "FOR-221 (arquivo 1) falhou no sandbox"
psql_ -d sandbox -f "$SQL225" >/dev/null 2>&1 || falha "FOR-225 falhou no sandbox"
psql_ -d sandbox -f "$SQL222_1" >/dev/null
psql_ -d sandbox -f "$SQL222_2" >/dev/null
psql_ -d sandbox -f "$SQL226_3" >/dev/null 2>&1 || falha "FOR-226 SQL 3 falhou"
psql_ -d sandbox -f "$SQL226_4" >/dev/null 2>&1 || falha "FOR-226 SQL 4 falhou"
psql_ -d sandbox -f "$SQL229_1" >/dev/null 2>&1 || falha "FOR-229 SQL 1 falhou"
ok "FOR-221 → FOR-225 → FOR-222 (1, 2) → FOR-226 (3, 4) → FOR-229 SQL 1 aplicados (arquivos reais)"
eq "$(val "select string_agg(proname || '=' || md5(prosrc), ',' order by proname) from pg_proc
             where pronamespace = 'public'::regnamespace and proname in ('is_admin','is_admin_or_crawler','is_parceiro')")" \
   "is_admin=854eed82c31fe1d7502cf326befc33b2,is_admin_or_crawler=aa4f3e78c24bc00fe3beafbb02f9ffe9,is_parceiro=9453e27a39b772b3e29b576291d6e04b" \
   "helpers vivos = texto dos arquivos da FOR-221/FOR-222 (md5 usado no drift do SQL 1)"
psql_ -d sandbox -c "create table sb.helpers_antes as select proname, prosrc, proacl::text as acl, md5(pg_get_functiondef(oid)) as def_md5 from pg_proc where pronamespace = 'public'::regnamespace and proname in ('is_admin','is_admin_or_crawler','is_parceiro','is_admin_or_parceiro','assert_admin','assert_admin_or_crawler','assert_admin_or_parceiro','_carteira_guard','is_internal_call','carteira_marcas')"

# ---- fixture -------------------------------------------------------------------------------------------
P1=10000000-0000-0000-0000-000000000001; P2=10000000-0000-0000-0000-000000000002
I1=20000000-0000-0000-0000-000000000011; I2=20000000-0000-0000-0000-000000000012; I3=20000000-0000-0000-0000-000000000021
CB=40000000-0000-0000-0000-0000000000b1; CB2=40000000-0000-0000-0000-0000000000b2; CC=40000000-0000-0000-0000-0000000000c1
CA=40000000-0000-0000-0000-0000000000a1; CVAZ=40000000-0000-0000-0000-0000000000b3
psql_ -d sandbox <<EOF
INSERT INTO processos (id, processo_codigo, ente_esfera) VALUES ('$P1', 'P1', 'estadual'), ('$P2', 'P2', 'municipal');
INSERT INTO incidentes (id, processo_id, processo_codigo, numero_incidente) VALUES
  ('$I1', '$P1', 'I1', 'i1'), ('$I2', '$P1', 'I2', 'i2'), ('$I3', '$P2', 'I3', 'i3');
-- volume para provar que o helper NÃO roda por linha
INSERT INTO incidentes (processo_id, processo_codigo) SELECT '$P2', 'V' || g FROM generate_series(1, 2000) g;
INSERT INTO andamentos (incidente_id, data) VALUES ('$I1', '2026-11-01');
INSERT INTO cumprimentos (processo_id, processo_codigo) VALUES ('$P1', 'C1');
INSERT INTO partes (incidente_id, processo_id, papel, nome) VALUES ('$I1', '$P1', 'ativa', 'FULANO');
INSERT INTO djen_depre VALUES ('00100010020218260500', 'T', null, false);
INSERT INTO coleta_runs (rotina, status) VALUES ('r', 'sucesso');
INSERT INTO classificacao_regras (c) VALUES ('a'); INSERT INTO coleta_config (c) VALUES ('a');
INSERT INTO djen_advogados (c) VALUES ('a'); INSERT INTO djen_dias (c) VALUES ('a');
INSERT INTO djen_link_diag (c) VALUES ('a'); INSERT INTO eproc_pendentes (c) VALUES ('a');
INSERT INTO carteiras (id, owner_id, nome, created_at) VALUES
  ('$CB', '$U_B', 'B principal', '2026-01-01'), ('$CB2', '$U_B', 'B segunda', '2026-01-02'),
  ('$CC', '$U_C', 'C dele', '2026-01-03'), ('$CA', '$U_ADMIN', 'Admin', '2026-01-04'), ('$CVAZ', '$U_B', 'B vazia', '2026-01-05');
-- CB: processo P1 (01/01) + avulso I1 (01/03) → I1 vem do processo; avulso I3 (01/02)
-- CB2: avulso I1 (01/02) + processo P1 (01/05) → I1 vem do avulso; I2 do processo
INSERT INTO carteira_itens (carteira_id, tipo, processo_id, incidente_id, created_at) VALUES
  ('$CB', 'processo', '$P1', null, '2026-01-01'), ('$CB', 'incidente', null, '$I1', '2026-03-01'),
  ('$CB', 'incidente', null, '$I3', '2026-02-01'),
  ('$CB2', 'incidente', null, '$I1', '2026-02-01'), ('$CB2', 'processo', '$P1', null, '2026-05-01'),
  ('$CC', 'processo', '$P1', null, '2026-01-01'),
  ('$CA', 'incidente', null, '$I2', '2026-04-04');
EOF
ok "fixture: 2 processos, 2003 incidentes, 5 carteiras (3 de B, 1 de C, 1 do admin), 1 linha em cada tabela da FOR-225"

# ---- baselines (antes desta issue) ---------------------------------------------------------------------
teste_ok "$SQL221_2" "FOR-221 TESTE" "for221_2 baseline"
teste_ok "$SQL225_T" "FOR-225 TESTE" "for225 baseline"
ban "$U_X" "now() + interval '1 hour'"
eq "$(como "$XA" "select public.is_admin()::text || public.is_admin_or_crawler()::text" | tail -1)" "truetrue" \
   "controle: ANTES do SQL 1, conta desativada com JWT de admin ainda é admin (a janela que a FOR-232 fecha)"
ban "$U_X" "null"

# =====================================================================================================
echo "== SQL 1: pré-requisitos e drift =="
# =====================================================================================================
psql_ -d sandbox -c "alter table auth.users rename column banned_until to banned_until_x"
contem "$(psql_ -d sandbox -f "$SQL1" 2>&1 || true)" "auth.users.banned_until não existe" "SQL 1 sem a coluna banned_until aborta"
psql_ -d sandbox -c "alter table auth.users rename column banned_until_x to banned_until"
psql_ -d sandbox -c "create or replace function public.is_parceiro() returns boolean language sql stable security definer set search_path = public as \$\$ select coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'parceiro' -- mudança externa
\$\$"
contem "$(psql_ -d sandbox -f "$SQL1" 2>&1 || true)" "is_parceiro() mudou desde a FOR-221/FOR-222" "SQL 1: drift detectado (is_parceiro alterado por fora)"
eq "$(val "select to_regprocedure('public._conta_desativada()') is null and to_regclass('for221_backup.for232_funcoes') is null")" "t" "… e nada mudou"
psql_ -d sandbox -c "$(val "select 'create or replace function public.is_parceiro() returns boolean language sql stable security definer set search_path = public as \$x\$' || prosrc || '\$x\$' from sb.helpers_antes where proname = 'is_parceiro'")"
eq "$(val "select md5(prosrc) from pg_proc where proname = 'is_parceiro'")" "9453e27a39b772b3e29b576291d6e04b" "is_parceiro vivo restaurado"

# =====================================================================================================
echo "== SQL 1: aplicação (2x) =="
# =====================================================================================================
saida="$(psql_ -d sandbox -f "$SQL1" 2>&1)" || { echo "$saida"; falha "SQL 1 falhou"; }
contem "$saida" "FOR-232 SQL 1: ok" "SQL 1 aplicado (auto-checagem ok)"
estado() { val "select md5(string_agg(proname || md5(pg_get_functiondef(oid)) || coalesce(proacl::text, ''), ',' order by proname)) from pg_proc where pronamespace = 'public'::regnamespace"; }
d1=$(estado)
saida="$(psql_ -d sandbox -f "$SQL1" 2>&1)" || { echo "$saida"; falha "reaplicar SQL 1 falhou"; }
eq "$(estado)" "$d1" "SQL 1 reaplicado: definições e ACL idênticas (idempotente)"
eq "$(val "select string_agg(b.proname, ',' order by b.proname) from for221_backup.for232_funcoes f join sb.helpers_antes b on b.prosrc = f.prosrc")" \
   "is_admin,is_admin_or_crawler,is_parceiro" "backup = corpos vivos dos 3 helpers (mesmo após reaplicar)"
eq "$(val "select count(*) from pg_proc p join sb.helpers_antes b on b.proname = p.proname where p.pronamespace = 'public'::regnamespace and p.proacl::text <> b.acl")" "0" \
   "ACL de todos os helpers/guards igual à de antes"
eq "$(val "select count(*) from pg_proc p join sb.helpers_antes b on b.proname = p.proname where p.pronamespace = 'public'::regnamespace and p.prosrc <> b.prosrc")" "3" \
   "só os 3 helpers mudaram de corpo (is_admin_or_parceiro, assert_*, _carteira_guard, is_internal_call, carteira_marcas intactos)"
eq "$(val "select proacl::text from pg_proc where proname = '_conta_desativada'")" "{postgres=X/postgres,service_role=X/postgres}" "_conta_desativada: só service_role"
eq "$(val "select has_table_privilege('authenticated', 'for221_backup.for232_funcoes', 'select')")" "f" "backup sem leitura para authenticated"

# =====================================================================================================
echo "== conta desativada × ativa (mesmo id, cada papel) =="
# =====================================================================================================
helpers() { como "$1" "select public.is_admin()::text || ',' || public.is_admin_or_crawler()::text || ',' || public.is_parceiro()::text || ',' || public.is_admin_or_parceiro()::text" | tail -1; }
rpcs() {  # grid (admin_ou_parceiro) | merge (worker) | carteira | leitura com RLS
  echo "$(try authenticated "$1" "select public.contar_processos_incidente(p_q => '00')")|$(try authenticated "$1" "select public.merge_legado_processo(gen_random_uuid(), gen_random_uuid())")|$(try authenticated "$1" "select * from public.carteira_listar()")|$(try authenticated "$1" "select count(*) from public.incidentes")"
}
eq "$(helpers "$XA")|$(helpers "$XC")|$(helpers "$XP")" "true,true,false,true|false,true,false,false|false,false,true,true" "ativa (banned_until nulo): admin, crawler e parceiro com o papel"
ban "$U_X" "now() + interval '1 hour'"
eq "$(helpers "$XA")|$(helpers "$XC")|$(helpers "$XP")" "false,false,false,false|false,false,false,false|false,false,false,false" "desativada: os 4 helpers negam para os 3 papéis"
eq "$(rpcs "$XA")" "forbidden|forbidden|forbidden|ok" "desativada (admin): grid, worker e carteira forbidden"
eq "$(como "$XA" "select count(*) from public.incidentes" | tail -1)|$(como "$XC" "select count(*) from public.processos" | tail -1)" "0|0" "desativada: RLS devolve 0 linhas (admin em incidentes, crawler em processos)"
eq "$(try authenticated "$XC" "insert into public.coleta_runs (rotina) values ('x')")|$(try authenticated "$XC" "select public.merge_legado_processo(gen_random_uuid(), gen_random_uuid())")" "negado_rls|forbidden" "desativada (crawler): escrita negada pela RLS e RPC de worker forbidden"
eq "$(rpcs "$XP")" "forbidden|forbidden|forbidden|ok" "desativada (parceiro): grid e carteira forbidden"
eq "$(como "$ADMIN" "select public.is_admin()::text" | tail -1)|$(como "$CRAWLER" "select public.is_admin_or_crawler()::text" | tail -1)|$(como "$PB" "select public.is_parceiro()::text" | tail -1)" "true|true|true" "outras contas ativas não são afetadas"
ban "$U_X" "now() - interval '1 minute'"
eq "$(helpers "$XA")|$(helpers "$XP")" "true,true,false,true|false,false,true,true" "reativada (banned_until no passado): papel volta"
eq "$(rpcs "$XA")" "ok|ok|ok|ok" "reativada (admin): grid, worker e carteira ok"
eq "$(como "$XA" "select count(*) from public.incidentes" | tail -1)" "2003" "reativada (admin): RLS devolve tudo"
ban "$U_X" "null"
eq "$(try service_role "$SERVICE" "select public.contar_processos_incidente(p_q => '00')")|$(val "select public.is_admin()::text")|$(val "select (select count(*) from public.incidentes)::text")" "ok|false|2003" \
   "service_role ok; postgres sem JWT (cron): is_admin false como antes, mas o assert_* passa por is_internal_call"
eq "$(try none "" "select public.contar_processos_incidente(p_q => '00')")" "ok" "chamada interna (sem JWT) segue passando no guard"
# JWT com sub de usuário que não existe em auth.users: igual a antes (não é 'desativado')
eq "$(helpers "$(claims 00000000-0000-0000-0000-00000000dead admin)")" "true,true,false,true" "sub fora de auth.users: comportamento de antes (só o ban corta)"

# =====================================================================================================
echo "== custo: helper avaliado 1x por statement (InitPlan) =="
# =====================================================================================================
plano=$(como "$CRAWLER" "explain select count(*) from public.incidentes")
contem "$plano" "InitPlan" "EXPLAIN incidentes (crawler): policy vira InitPlan"
[[ "$plano" != *"Filter: is_admin"* ]] && ok "… sem helper no filtro por linha" || falha "helper aparece como filtro por linha: $plano"
chamadas() {  # <claims> <sql> → calls de is_admin_or_crawler e _conta_desativada na transação
  psql_ -d sandbox -At -c "begin" -c "set local role authenticated" -c "set local request.jwt.claims = '$1'" -c "$2" -c "reset role" \
    -c "select pg_stat_get_xact_function_calls('public.is_admin_or_crawler()'::regprocedure) || ',' || pg_stat_get_xact_function_calls('public._conta_desativada()'::regprocedure)" -c "commit" | tail -1
}
eq "$(chamadas "$CRAWLER" "select count(*) from public.incidentes")" "1,1" "crawler lendo 2003 incidentes: 1 chamada do helper e 1 lookup em auth.users"
eq "$(chamadas "$ADMIN" "select count(*) from public.incidentes i join public.processos p on p.id = i.processo_id")" "2,2" \
   "admin num join de 2 tabelas com RLS: 1 helper e 1 lookup por TABELA (InitPlan de cada policy), não por linha"
eq "$(chamadas "$CRAWLER" "update public.incidentes set fase = fase where processo_codigo like 'V%'")" "2,2" "UPDATE de 2000 linhas (crawler): 2 chamadas no statement (InitPlan do USING + do WITH CHECK), não 2000"

# =====================================================================================================
echo "== SQL 2: pré-requisitos, aplicação (2x) =="
# =====================================================================================================
psql_ -d sandbox -c "create table sb.classe_antes as select * from for221_backup.classificacao"
saida="$(psql_ -d sandbox -f "$SQL2" 2>&1)" || { echo "$saida"; falha "SQL 2 falhou"; }
contem "$saida" "FOR-233 SQL 2: ok" "SQL 2 aplicado (auto-checagem ok)"
d2=$(estado)
psql_ -d sandbox -f "$SQL2" >/dev/null 2>&1 || falha "reaplicar SQL 2 falhou"
eq "$(estado)" "$d2" "SQL 2 reaplicado: idêntico"
eq "$(val "select string_agg(proname || ':' || proacl::text, ' ' order by proname) from pg_proc where proname in ('carteira_obter','carteira_marcas_de')")" \
   "carteira_marcas_de:{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres} carteira_obter:{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}" "ACL: authenticated + service_role, sem anon/PUBLIC"
eq "$(val "select md5(prosrc) = (select md5(prosrc) from sb.helpers_antes where proname = 'carteira_marcas') from pg_proc where proname = 'carteira_marcas'")|$(val "select count(*) from pg_proc where proname like 'carteira_marcas%'")" "t|2" "carteira_marcas(uuid[]) intacta, sem overload (só carteira_marcas + carteira_marcas_de)"
saida="$(psql_ -d sandbox -f "$SQL226_3" 2>&1)" || { echo "$saida"; falha "reaplicar for220_3 depois do SQL 2 falhou"; }
contem "$saida" "FOR-226 SQL 3: ok" "for220_3 (FOR-226) reaplicado depois do SQL 2: auto-checagem ajustada segue ok"

# =====================================================================================================
echo "== FOR-233: carteira_obter e carteira_marcas_de =="
# =====================================================================================================
obter() { como "$1" "select id || '|' || owner_id || '|' || nome || '|' || qtd_itens || '|' || qtd_incidentes from public.carteira_obter('$2')" | tail -1; }
listar_linha() { como "$ADMIN" "select id || '|' || owner_id || '|' || nome || '|' || qtd_itens || '|' || qtd_incidentes from public.carteira_listar(null, true) where id = '$1'" | tail -1; }
eq "$(obter "$PB" "$CB")" "$CB|$U_B|B principal|3|3" "dono (parceiro B) obtém a carteira dele: 3 itens, 3 incidentes (I1, I2 via P1; I3)"
eq "$(obter "$ADMIN" "$CB")" "$(listar_linha "$CB")" "admin obtém carteira alheia = linha de carteira_listar(p_todas)"
eq "$(obter "$ADMIN" "$CVAZ")" "$CVAZ|$U_B|B vazia|0|0" "carteira vazia: contagens 0"
eq "$(como "$ADMIN" "select count(*) from public.carteira_obter('$CC')" | tail -1)|$(como "$ADMIN" "select created_at from public.carteira_obter('$CA')" | tail -1 | cut -c1-10)" "1|2026-01-04" "admin: 1 linha; created_at da tabela"
eq "$(try authenticated "$PC" "select * from public.carteira_obter('$CB')")|$(try authenticated "$PB" "select * from public.carteira_obter('$CA')")" "forbidden|forbidden" "parceiro nunca obtém carteira de terceiro (de outro parceiro nem do admin)"
eq "$(try authenticated "$ADMIN" "select * from public.carteira_obter(gen_random_uuid())")|$(try authenticated "$ADMIN" "select * from public.carteira_obter(null)")" "forbidden|forbidden" "inexistente ou nulo → forbidden (não sonda ids)"
eq "$(try authenticated "$CRAWLER" "select * from public.carteira_obter('$CB')")|$(try authenticated "$SEMP" "select * from public.carteira_obter('$CB')")|$(try anon "$ANON" "select * from public.carteira_obter('$CB')")|$(try service_role "$SERVICE" "select * from public.carteira_obter('$CB')")" \
   "forbidden|forbidden|negado|ok" "carteira_obter: crawler e sem papel forbidden, anon negado, service_role ok"

marcas_de() { como "$1" "select string_agg(incidente_id::text || ':' || carteira_id::text || ':' || nome || ':' || tipo || ':' || to_char(adicionado_em, 'YYYY-MM-DD'), ' ' order by incidente_id) from public.carteira_marcas_de('$2', array['$I1','$I2','$I3']::uuid[])" | tail -1; }
marcas_dono() { como "$1" "select string_agg(incidente_id::text || ':' || carteira_id::text || ':' || nome || ':' || tipo || ':' || to_char(adicionado_em, 'YYYY-MM-DD'), ' ' order by incidente_id) from public.carteira_marcas(array['$I1','$I2','$I3']::uuid[]) where carteira_id = '$2'" | tail -1; }
eq "$(marcas_de "$PB" "$CB")" "$I1:$CB:B principal:processo:2026-01-01 $I2:$CB:B principal:processo:2026-01-01 $I3:$CB:B principal:incidente:2026-02-01" \
   "dono: I1 vem do processo (mais antigo que o avulso), I2 via processo, I3 avulso"
eq "$(marcas_de "$PB" "$CB2")" "$I1:$CB2:B segunda:incidente:2026-02-01 $I2:$CB2:B segunda:processo:2026-05-01" "CB2: I1 do avulso (mais antigo), I2 do processo; I3 fora"
for c in "$CB" "$CB2"; do
  eq "$(marcas_de "$ADMIN" "$c")" "$(marcas_dono "$PB" "$c")" "admin em carteira alheia ($c) = carteira_marcas do dono filtrada pela carteira"
done
eq "$(marcas_de "$ADMIN" "$CC")" "$(marcas_dono "$PC" "$CC")" "admin na carteira de C = marcas de C"
eq "$(marcas_de "$ADMIN" "$CA")" "$(marcas_dono "$ADMIN" "$CA")" "admin na própria carteira = carteira_marcas dele"
eq "$(marcas_dono "$ADMIN" "$CB")" "" "controle: carteira_marcas (sem carteira) do admin NÃO vê a carteira de B (o problema da FOR-233)"
eq "$(try authenticated "$PC" "select * from public.carteira_marcas_de('$CB', array['$I1']::uuid[])")|$(try authenticated "$PB" "select * from public.carteira_marcas_de('$CA', array['$I2']::uuid[])")" "forbidden|forbidden" "parceiro nunca vê marcas de carteira de terceiro"
eq "$(como "$PB" "select count(*) from public.carteira_marcas_de('$CB', null)" | tail -1)|$(como "$PB" "select count(*) from public.carteira_marcas_de('$CB', array[]::uuid[])" | tail -1)|$(como "$PB" "select count(*) from public.carteira_marcas_de('$CVAZ', array['$I1']::uuid[])" | tail -1)" "0|0|0" "lista nula/vazia ou carteira vazia → 0 linhas"
contem "$(try authenticated "$PB" "select * from public.carteira_marcas_de('$CB', array(select gen_random_uuid() from generate_series(1, 501)))")" "lote_grande" "teto de 500 ids"
eq "$(try authenticated "$CRAWLER" "select * from public.carteira_marcas_de('$CB', array[]::uuid[])")|$(try authenticated "$SEMP" "select * from public.carteira_marcas_de('$CB', array[]::uuid[])")|$(try anon "$ANON" "select * from public.carteira_marcas_de('$CB', array[]::uuid[])")|$(try authenticated "$ADMIN" "select * from public.carteira_marcas_de(gen_random_uuid(), array[]::uuid[])")" \
   "forbidden|forbidden|negado|forbidden" "carteira_marcas_de: crawler/sem papel forbidden, anon negado, inexistente forbidden"
eq "$(como "$PB" "select count(*) - count(distinct incidente_id) from public.carteira_marcas_de('$CB', array['$I1','$I2','$I3']::uuid[])" | tail -1)" "0" "1 linha por incidente"
ban "$U_B" "now() + interval '1 hour'"
eq "$(try authenticated "$PB" "select * from public.carteira_obter('$CB')")|$(try authenticated "$PB" "select * from public.carteira_marcas_de('$CB', array[]::uuid[])")" "forbidden|forbidden" "dono desativado: forbidden nas duas"
eq "$(obter "$ADMIN" "$CB")" "$CB|$U_B|B principal|3|3" "… e o admin segue vendo a carteira do desativado (dados guardados)"
ban "$U_B" "null"

# =====================================================================================================
echo "== testes pós-aplicação =="
# =====================================================================================================
teste_ok "$TESTE" "FOR-232/233 TESTE" "teste pós-aplicação FOR-232/233"
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
contem "$out" "usuário fictício inserido em auth.users" "… simulação por insert de usuário fictício"
contem "$out" "carteira_marcas_de (admin) = carteira_marcas do dono" "… equivalência numa carteira real"
eq "$(val "select count(*) from auth.users where id = '00000000-0000-0000-0000-00000000f232'")|$(val "select count(*) from coleta_runs where rotina like '__for232%'")" "0|0" "… e nada sobrou (usuário fictício e escrita desfeitos)"
# caminho alternativo: insert recusado → update de banned_until de um usuário existente (também desfeito)
psql_ -d sandbox -c "create function sb.recusa() returns trigger language plpgsql as \$\$ begin raise exception 'insert recusado'; end \$\$; create trigger recusa before insert on auth.users for each row execute function sb.recusa()"
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
grep -q "FOR-232/233 TESTE: 0 falha(s)" <<<"$out" && grep -q "usuário existente (não crawler) alterado e desfeito" <<<"$out" || { echo "$out"; falha "teste pelo caminho do update falhou"; }
ok "teste pós-aplicação pelo caminho do update (insert recusado): 0 falhas"
eq "$(val "select count(*) from auth.users where banned_until is not null")" "0" "… e nenhum banned_until ficou gravado"
psql_ -d sandbox -c "drop trigger recusa on auth.users"
teste_ok "$SQL221_2" "FOR-221 TESTE" "for221_2 depois dos SQL 1 e 2 (varredura inclui carteira_obter/carteira_marcas_de)"
teste_ok "$SQL225_T" "FOR-225 TESTE" "for225 depois dos SQL 1 e 2"

# controle negativo: helper sem a regra → o teste acusa
psql_ -d sandbox -c "$(val "select 'create or replace function public.is_parceiro() returns boolean language sql stable security definer set search_path = public as \$x\$' || prosrc || '\$x\$' from sb.helpers_antes where proname = 'is_parceiro'")"
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
grep -q "✘  parceiro  select public.is_parceiro()::text" <<<"$out" && grep -q "✘  varredura" <<<"$out" || { echo "$out"; falha "controle negativo: o teste não acusou is_parceiro sem a regra"; }
ok "controle negativo: com is_parceiro antigo o teste acusa helper e varredura ($(grep -o 'FOR-232/233 TESTE: [0-9]* falha(s)' <<<"$out"))"
# controle negativo: policy sem o (select ...) → EXPLAIN acusa filtro por linha
psql_ -d sandbox -c "alter policy partes_admin_ou_crawler on public.partes using (public.is_admin_or_crawler())"
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
grep -q "✘  EXPLAIN partes" <<<"$out" || { echo "$out"; falha "controle negativo: EXPLAIN não acusou policy por linha"; }
ok "controle negativo: policy sem (select …) é acusada pelo EXPLAIN do teste"
psql_ -d sandbox -c "alter policy partes_admin_ou_crawler on public.partes using ((select public.is_admin_or_crawler()))"
psql_ -d sandbox -f "$SQL1" >/dev/null 2>&1 || falha "reaplicar SQL 1 sobre is_parceiro antigo falhou"
teste_ok "$TESTE" "FOR-232/233 TESTE" "SQL 1 reaplicado sobre o helper antigo: teste volta a 0 falhas"

# =====================================================================================================
echo "== ROLLBACK (extraído do cabeçalho de cada arquivo) e reaplicação =="
# =====================================================================================================
rollback_de "$SQL2" | psql_ -d sandbox 2>&1 | grep -E "ERRO|ERROR" && falha "rollback do SQL 2 falhou" || true
rollback_de "$SQL1" | psql_ -d sandbox 2>&1 | grep -E "ERRO|ERROR" && falha "rollback do SQL 1 falhou" || true
eq "$(val "select count(*) from pg_proc p join sb.helpers_antes b on b.proname = p.proname where p.pronamespace = 'public'::regnamespace and (p.prosrc <> b.prosrc or p.proacl::text <> b.acl or md5(pg_get_functiondef(p.oid)) <> b.def_md5)")" "0" \
   "rollback: helpers/guards/carteira_marcas com definição e ACL de antes"
eq "$(val "select count(*) from pg_proc where proname in ('_conta_desativada','carteira_obter','carteira_marcas_de')")|$(val "select count(*) from (select * from for221_backup.classificacao except select * from sb.classe_antes) x")|$(val "select count(*) from (select * from sb.classe_antes except select * from for221_backup.classificacao where nome <> '_conta_desativada') x")" \
   "0|0|1" "rollback: funções novas removidas; classificação = a de antes do SQL 2 sem a linha do SQL 1"
ban "$U_X" "now() + interval '1 hour'"
eq "$(helpers "$XA")" "true,true,false,true" "rollback: volta o comportamento antigo (desativada ainda admin até o JWT expirar)"
ban "$U_X" "null"
teste_ok "$SQL221_2" "FOR-221 TESTE" "for221_2 depois do rollback"
for f in "$SQL1" "$SQL2"; do psql_ -d sandbox -f "$f" >/dev/null 2>&1 || falha "reaplicar $(basename "$f") depois do rollback falhou"; done
eq "$(estado)" "$d2" "reaplicação depois do rollback: estado idêntico ao 1º apply"
teste_ok "$TESTE" "FOR-232/233 TESTE" "teste pós-aplicação após rollback + reapply"
teste_ok "$SQL221_2" "FOR-221 TESTE" "for221_2 após reapply"
teste_ok "$SQL225_T" "FOR-225 TESTE" "for225 após reapply"

echo
echo "TODOS OS CENÁRIOS PASSARAM"
