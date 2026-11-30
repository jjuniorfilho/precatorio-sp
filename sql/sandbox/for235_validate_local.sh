#!/usr/bin/env bash
#
# FOR-235 (FOR-220 · Módulo Carteira) — valida num Postgres local descartável:
#   sql/2026-11-30_for235_carteira_painel_incidente.sql   (painel do incidente + limite "Enriquecer precatório")
#   sql/2026-11-30_for235_teste_pos_aplicacao.sql
#   o bloco ROLLBACK-BEGIN/END e a reaplicação; a varredura de guard da FOR-221 (for221_2) depois da migration.
#
# Base: a cadeia real até produção de 2026-11-29 (FOR-221 → 225 → 222 → 226 → 229 → 232/233), montada pelo mesmo
# setup de sql/sandbox/for232_233_validate_local.sh (copiado abaixo; ver aquele arquivo para o detalhe).
#
# NÃO toca produção. Requer PostgreSQL 15+. Uso: sql/sandbox/for235_validate_local.sh
set -euo pipefail

PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@15/bin}"
PORT="${PORT_SANDBOX:-54367}"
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
SQL235="$ROOT/sql/2026-11-30_for235_carteira_painel_incidente.sql"
TESTE235="$ROOT/sql/2026-11-30_for235_teste_pos_aplicacao.sql"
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

# =====================================================================================================
# Estado de produção de 2026-11-30: FOR-232/233 aplicadas; colunas reais de djen_depre e o log da FOR-171
# =====================================================================================================
psql_ -d sandbox -f "$SQL1" >/dev/null 2>&1 || falha "FOR-232/233 SQL 1 falhou"
psql_ -d sandbox -f "$SQL2" >/dev/null 2>&1 || falha "FOR-232/233 SQL 2 falhou"
psql_ -d sandbox <<'EOF2'
ALTER TABLE public.djen_depre ADD COLUMN cnj text, ADD COLUMN valor_acao bigint, ADD COLUMN status text, ADD COLUMN classe text,
  ADD COLUMN data_base date, ADD COLUMN devedora text, ADD COLUMN origem_cnjs text[], ADD COLUMN andamentos jsonb,
  ADD COLUMN ficha_crawled_at timestamptz;
CREATE TABLE public.pagamentos_consultas_log (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_depre text NOT NULL, iniciada_em timestamptz NOT NULL DEFAULT now(),
  finalizada_em timestamptz, origem text, resultado text, tentativas integer, situacao text, qtd_pagamentos integer,
  data_consulta_portal text, erro text, etapa_falha text, passos jsonb, criado_em timestamptz DEFAULT now(), erro_categoria text);
REVOKE ALL ON public.pagamentos_consultas_log FROM anon, authenticated;
EOF2
D1='0010001-00.2021.8.26.0500'; D3='0020002-00.2022.8.26.0500'; DX='0030003-00.2023.8.26.0500'
psql_ -d sandbox <<EOF2
UPDATE incidentes SET numero_depre = '$D1', valor_acao = 1000 WHERE id = '$I1';
UPDATE incidentes SET numero_depre = '$D3' WHERE id = '$I3';
UPDATE djen_depre SET cnj = '$D1', valor_acao = 900, status = 'Em andamento', classe = 'Precatório', devedora = 'ESTADO',
  origem_cnjs = array['1000001-00.2019.8.26.0053'], andamentos = '[{"data":"2026-10-01","descricao":"x"}]'
 WHERE cnj_normalizado = '00100010020218260500';
INSERT INTO precatorios_pagamentos VALUES ('$D1', 100), ('$D1', 50), ('$DX', 999);
INSERT INTO andamentos (incidente_id, data, descricao) VALUES ('$I1', '2026-11-10', 'mais novo'), ('$I2', '2026-11-11', 'do I2');
INSERT INTO partes (incidente_id, processo_id, papel, nome) VALUES ('$I1', '$P1', 'passiva', 'ESTADO DE SP'), ('$I2', '$P1', 'ativa', 'OUTRO');
INSERT INTO pagamentos_consultas_log (processo_depre, iniciada_em, resultado) VALUES
  ('$D1', now() - interval '2 day', 'nao_consta'), ('$D1', now() - interval '1 day', 'encontrado'), ('$D3', now(), 'falha');
-- C já tem linha de limite ANTES da migration (o add column com default tem de preencher 1000)
INSERT INTO usuarios_limites (user_id, max_carteiras) VALUES ('$U_C', 5);
EOF2
ok "estado de 2026-11-30 (FOR-232/233 aplicadas, djen_depre/pagamentos/log com as colunas reais, DEPRE em I1 e I3)"

# =====================================================================================================
# FOR-235: aplicação e idempotência
# =====================================================================================================
saida="$(psql_ -d sandbox -f "$SQL235" 2>&1)" || { echo "$saida"; falha "FOR-235 SQL falhou"; }
contem "$saida" "FOR-235 SQL: ok" "migration aplicada (auto-checagem ok)"
saida="$(psql_ -d sandbox -f "$SQL235" 2>&1)" || { echo "$saida"; falha "reaplicar FOR-235 falhou"; }
ok "reaplicação idempotente"
eq "$(val "select max_enriquecer_mes from usuarios_limites where user_id = '$U_C'")" "1000" "linha existente recebe o padrão 1000"
contem "$(psql_ -d sandbox -c "update usuarios_limites set max_enriquecer_mes = -1 where user_id = '$U_C'" 2>&1 || true)" \
  "usuarios_limites_max_enriquecer_mes_check" "check rejeita limite negativo"

# =====================================================================================================
# carteira_incidente_detalhe
# =====================================================================================================
DET() { echo "select public.carteira_incidente_detalhe('$1', '$2')::text"; }
eq "$(try authenticated "$PB" "$(DET $CB $I1)")" "ok" "B: incidente avulso+processo na carteira dele"
eq "$(try authenticated "$PB" "$(DET $CB $I3)")" "ok" "B: incidente só avulso"
eq "$(try authenticated "$PB" "$(DET $CB $I2)")" "ok" "B: incidente só via processo"
eq "$(try authenticated "$PB" "$(DET $CB2 $I3)")" "forbidden" "B: incidente fora daquela carteira dele"
eq "$(try authenticated "$PB" "$(DET $CC $I1)")" "forbidden" "B: carteira do C"
eq "$(try authenticated "$PB" "$(DET $CVAZ $I1)")" "forbidden" "B: carteira vazia"
eq "$(try authenticated "$PB" "select public.carteira_incidente_detalhe('$CB', null)::text")" "forbidden" "B: incidente nulo"
eq "$(try authenticated "$PC" "$(DET $CC $I2)")" "ok" "C: incidente via processo na carteira dele"
eq "$(try authenticated "$ADMIN" "$(DET $CB $I1)")" "ok" "admin: carteira de B"
eq "$(try authenticated "$ADMIN" "$(DET $CA $I1)")" "forbidden" "admin: incidente fora da carteira do admin"
eq "$(try authenticated "$CRAWLER" "$(DET $CB $I1)")" "forbidden" "crawler"
eq "$(try authenticated "$SEMP" "$(DET $CB $I1)")" "forbidden" "login sem papel"
eq "$(try anon "$ANON" "$(DET $CB $I1)")" "negado" "anon sem EXECUTE"
J="$(como "$PB" "select public.carteira_incidente_detalhe('$CB', '$I1')" | tail -1)"
eq "$(jq -r '[keys[]] | join(",")' <<<"$J")" "andamentos,campos,depre,incidente,partes" "5 chaves, sem processo/outros incidentes"
eq "$(jq -r '.incidente.id + "|" + .incidente.numero_depre' <<<"$J")" "$I1|$D1" "incidente certo"
eq "$(jq -r '[.partes[].nome] | sort | join(",")' <<<"$J")" "ESTADO DE SP,FULANO" "só as partes do I1 (ativa e passiva)"
eq "$(jq -r '[.andamentos[].data] | join(",")' <<<"$J")" "2026-11-10,2026-11-01" "andamentos do I1 em ordem desc (sem o do I2)"
eq "$(jq -r '.depre | length' <<<"$J")" "1" "1 requisitório DEPRE"
eq "$(jq -r '.depre[0] | [.cnj, .classe, .devedora, (.valor_acao|tostring), (.origem_cnjs|join(";")), (.andamentos|length|tostring)] | join("|")' <<<"$J")" \
   "$D1|Precatório|ESTADO|900|1000001-00.2019.8.26.0053|1" "campos do requisitório"
eq "$(jq -r '.campos | [(.valor_pago|tostring), .titular_nome, (.acordo_homologado|tostring), .data_ultimo_andamento] | join("|")' <<<"$J")" \
   "150|T|false|2026-11-10" "campos da grid (valor pago 100+50, titular, acordo, último andamento)"
J3="$(como "$PB" "select public.carteira_incidente_detalhe('$CB', '$I2')" | tail -1)"
eq "$(jq -r '[(.depre|length), (.campos.valor_pago|tostring), (.partes|length)] | map(tostring) | join("|")' <<<"$J3")" "0|null|1" "incidente sem DEPRE: depre vazio, valor_pago nulo"
eq "$(como "$ADMIN" "select md5(public.carteira_incidente_detalhe('$CB', '$I1')::text)" | tail -1)" \
   "$(como "$PB" "select md5(public.carteira_incidente_detalhe('$CB', '$I1')::text)" | tail -1)" "admin e dono recebem o mesmo detalhe"

# =====================================================================================================
# carteira_consultas_pagamento
# =====================================================================================================
CON() { echo "select public.carteira_consultas_pagamento('$1', '$2', ${3:-20})::text"; }
eq "$(como "$PB" "select jsonb_array_length(public.carteira_consultas_pagamento('$CB', '$D1', 20))" | tail -1)" "2" "B: log do DEPRE do I1 (2 consultas)"
eq "$(como "$PB" "select public.carteira_consultas_pagamento('$CB', '$D1', 20)->0->>'resultado'" | tail -1)" "encontrado" "mais recente primeiro"
eq "$(como "$PB" "select jsonb_array_length(public.carteira_consultas_pagamento('$CB', '$D1', 1))" | tail -1)" "1" "p_limit respeitado"
eq "$(como "$PB" "select jsonb_array_length(public.carteira_consultas_pagamento('$CB', '00100010020218260500', 20))" | tail -1)" "2" "DEPRE sem pontuação: mesmo log (formato canônico)"
eq "$(try authenticated "$PB" "$(CON $CB 0010001-00.2021a.8.26.0500)")" "forbidden" "DEPRE com lixo no meio: forbidden"
eq "$(try authenticated "$PB" "$(CON $CB2 $D3)")" "forbidden" "B: DEPRE de incidente fora daquela carteira"
eq "$(try authenticated "$PC" "$(CON $CC $D3)")" "forbidden" "C: DEPRE do I3 (não está na carteira dele)"
eq "$(try authenticated "$PB" "$(CON $CB $DX)")" "forbidden" "B: DEPRE de nenhum incidente"
eq "$(try authenticated "$PB" "select public.carteira_consultas_pagamento('$CB', '', 20)::text")" "forbidden" "B: DEPRE vazio"
eq "$(try anon "$ANON" "$(CON $CB $D1)")" "negado" "anon"

# =====================================================================================================
# Enriquecer precatório: saldo, reserva, limite, estorno, mês, concorrência
# =====================================================================================================
SALDO() { como "$1" "select coalesce(limite::text, 'null') || '/' || usados from public.enriquecer_saldo()" | tail -1; }
RES() { echo "select public.enriquecer_reservar('$1', ${2:-null})::text"; }
eq "$(SALDO "$ADMIN")" "null/0" "admin: saldo ilimitado"
eq "$(SALDO "$PB")" "1000/0" "B sem linha de limite: 1000/0"
eq "$(SALDO "$PC")" "1000/0" "C com linha antiga: 1000/0"
eq "$(try authenticated "$SEMP" "select * from public.enriquecer_saldo()")" "forbidden" "login sem papel: saldo"
eq "$(como "$ADMIN" "$(RES $D1)" | tail -1)" '{"limite": null, "usados": 0, "consumo_id": null}' "admin sem carteira: não consome"
eq "$(val "select count(*) from enriquecer_consumo")" "0" "nenhum consumo do admin"
contem "$(try authenticated "$ADMIN" "$(RES 123)")" "processo_depre_invalido" "DEPRE inválido"
contem "$(try authenticated "$ADMIN" "$(RES 0010001-00.2021a.8.26.0500)")" "processo_depre_invalido" "DEPRE com lixo antes de .8.26.0500"
eq "$(val "select public._depre_canonico(' 00100010020218260500 ') || '|' || coalesce(public._depre_canonico('0010001-00.2021.8.26.0053'), 'null')")" "$D1|null" "_depre_canonico: sem pontuação → canônico; outro foro → null"
eq "$(try authenticated "$PB" "$(RES $D1)")" "forbidden" "B sem carteira"
eq "$(try authenticated "$PB" "$(RES $D3 "'$CB2'")")" "forbidden" "B: DEPRE fora daquela carteira"
eq "$(try authenticated "$PB" "$(RES $D1 "'$CC'")")" "forbidden" "B: carteira do C"
eq "$(try authenticated "$CRAWLER" "$(RES $D1 "'$CB'")")" "forbidden" "crawler"
eq "$(try anon "$ANON" "$(RES $D1 "'$CB'")")" "negado" "anon"
eq "$(como "$PB" "select public.enriquecer_reservar('00200020020228260500', '$CB')->>'usados'" | tail -1)" "1" "B reserva (DEPRE sem pontuação): usados 1"
eq "$(val "select processo_depre from enriquecer_consumo where user_id = '$U_B'")" "$D3" "consumo gravado no formato canônico"
eq "$(SALDO "$PB")" "1000/1" "saldo de B: 1000/1"
psql_ -d sandbox -c "insert into usuarios_limites (user_id, max_enriquecer_mes) values ('$U_B', 2)"
eq "$(como "$PB" "select public.enriquecer_reservar('$D1', '$CB')::text" | tail -1 | jq -r '[.limite, .usados] | map(tostring) | join("/")')" "2/2" "2ª reserva: 2/2"
eq "$(try authenticated "$PB" "$(RES $D1 "'$CB'")")" "erro P0001: limite_enriquecer" "3ª reserva: limite_enriquecer"
contem "$(psql_ -d sandbox -c "begin" -c "set local role authenticated" -c "set local request.jwt.claims = '$PB'" -c "$(RES $D1 "'$CB'")" 2>&1 || true)" "DETAIL:  2" "erro traz o limite no detail"
eq "$(val "select count(*) from enriquecer_consumo where user_id = '$U_B'")" "2" "limite estourado não grava consumo"
CID="$(val "select id from enriquecer_consumo where user_id = '$U_B' order by criado_em desc limit 1")"
eq "$(try authenticated "$PB" "select public.enriquecer_estornar('$CID')::text")" "negado" "parceiro não estorna"
eq "$(try service_role "$SERVICE" "select public.enriquecer_estornar('$CID')")" "ok" "service_role estorna"
eq "$(val "select public.enriquecer_estornar('$CID')")" "f" "estornar de novo: false (idempotente)"
eq "$(SALDO "$PB")" "2/1" "estorno libera 1"
psql_ -d sandbox -c "insert into enriquecer_consumo (user_id, processo_depre, criado_em) values ('$U_B', '$D1', (date_trunc('month', now() at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo') - interval '1 second')"
eq "$(SALDO "$PB")" "2/1" "consumo do mês anterior (1 s antes da virada em SP) não conta"
psql_ -d sandbox -c "insert into enriquecer_consumo (user_id, processo_depre, criado_em) values ('$U_B', '$D1', date_trunc('month', now() at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo')"
eq "$(SALDO "$PB")" "2/2" "consumo na virada do mês em SP conta"
ENVELHECE() { psql_ -d sandbox -c "update enriquecer_consumo set criado_em = greatest(criado_em - interval '2 minutes', date_trunc('month', now() at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo') where criado_em > now() - interval '1 minute'" >/dev/null; }
psql_ -d sandbox -c "update usuarios_limites set max_enriquecer_mes = null where user_id = '$U_B'"
eq "$(SALDO "$PB")" "null/2" "limite nulo = ilimitado"
ENVELHECE
eq "$(try authenticated "$PB" "$(RES $D1 "'$CB'")")" "ok" "ilimitado reserva acima de 2"
psql_ -d sandbox -c "update usuarios_limites set max_enriquecer_mes = 0 where user_id = '$U_B'"
eq "$(try authenticated "$PB" "$(RES $D1 "'$CB'")")" "erro P0001: limite_enriquecer" "limite 0 bloqueia"
# ritmo: no máximo 3 disparos por minuto, mesmo ilimitado
psql_ -d sandbox -c "update usuarios_limites set max_enriquecer_mes = null where user_id = '$U_B'"
ENVELHECE
for k in 1 2 3; do eq "$(try authenticated "$PB" "$(RES $D1 "'$CB'")")" "ok" "ritmo: disparo $k no minuto"; done
eq "$(try authenticated "$PB" "$(RES $D1 "'$CB'")")" "erro P0001: enriquecer_aguarde" "ritmo: 4º no mesmo minuto → enriquecer_aguarde"
ENVELHECE
eq "$(try authenticated "$PB" "$(RES $D1 "'$CB'")")" "ok" "ritmo: depois de 1 minuto volta a aceitar"
ENVELHECE
# teto de tentativas: estornadas não contam no limite, mas tentativas ≤ 2× limite
psql_ -d sandbox -c "update enriquecer_consumo set estornado_em = now() where user_id = '$U_B'" >/dev/null
psql_ -d sandbox -c "update usuarios_limites set max_enriquecer_mes = 1 where user_id = '$U_B'"
eq "$(SALDO "$PB")" "1/0" "tudo estornado: 0 usados"
eq "$(try authenticated "$PB" "$(RES $D1 "'$CB'")")" "erro P0001: limite_enriquecer" "teto de tentativas: já há ≥ 2× limite no mês (estornadas incluídas)"
psql_ -d sandbox -c "delete from enriquecer_consumo where user_id = '$U_B'" >/dev/null
eq "$(try authenticated "$PB" "$(RES $D1 "'$CB'")")" "ok" "teto de tentativas: sem tentativas, aceita"
psql_ -d sandbox -c "update enriquecer_consumo set estornado_em = now() where user_id = '$U_B'" >/dev/null
ENVELHECE
eq "$(try authenticated "$PB" "$(RES $D1 "'$CB'")")" "ok" "1 estornada + 1 nova = 2 tentativas = 2× limite (ainda aceita a 2ª)"
psql_ -d sandbox -c "update enriquecer_consumo set estornado_em = now() where user_id = '$U_B'" >/dev/null
ENVELHECE
eq "$(try authenticated "$PB" "$(RES $D1 "'$CB'")")" "erro P0001: limite_enriquecer" "3ª tentativa com limite 1 → bloqueia mesmo com tudo estornado"
ENVELHECE
# concorrência: limite = usados + 1; a sessão 1 reserva e segura a transação; a 2 tem de esperar o lock e estourar
psql_ -d sandbox -c "delete from enriquecer_consumo where user_id = '$U_B'" >/dev/null
U3=0
psql_ -d sandbox -c "update usuarios_limites set max_enriquecer_mes = $((U3 + 1)) where user_id = '$U_B'"
( psql_ -d sandbox -c "begin" -c "set local role authenticated" -c "set local request.jwt.claims = '$PB'" \
    -c "$(RES $D1 "'$CB'")" -c "select pg_sleep(2)" -c "commit" >/dev/null 2>&1 ) &
BG=$!
sleep 0.5
R2="$(try authenticated "$PB" "$(RES $D1 "'$CB'")")"
wait $BG
eq "$R2" "erro P0001: limite_enriquecer" "duas reservas simultâneas: a 2ª espera o lock e estoura"
eq "$(SALDO "$PB")" "$((U3 + 1))/$((U3 + 1))" "só 1 consumo gravado na corrida"

# ban: conta desativada não consulta nem reserva
ban "$U_B" "now() + interval '1 hour'"
eq "$(try authenticated "$PB" "$(DET $CB $I1)")" "forbidden" "B desativado: detalhe"
eq "$(try authenticated "$PB" "select * from public.enriquecer_saldo()")" "forbidden" "B desativado: saldo"
ban "$U_B" "null"
eq "$(val "select has_table_privilege('authenticated', 'public.enriquecer_consumo', 'select')::text || has_table_privilege('anon', 'public.enriquecer_consumo', 'select')::text")" "falsefalse" "enriquecer_consumo fechada"

# =====================================================================================================
# Varreduras e testes pós-aplicação
# =====================================================================================================
teste_ok "$SQL221_2" "FOR-221 TESTE" "for221_2 depois da FOR-235 (varredura de guard inclui as RPCs novas)"
teste_ok "$TESTE" "FOR-232/233 TESTE" "teste da FOR-232/233 depois da FOR-235"
ENVELHECE
teste_ok "$TESTE235" "FOR-235 TESTE" "teste pós-aplicação da FOR-235"
psql_ -d sandbox -c "update usuarios_limites set max_enriquecer_mes = null where user_id = '$U_B'"
ENVELHECE
ANTES="$(SALDO "$PB")"
out="$(psql_ -d sandbox -f "$TESTE235" 2>&1 || true)"
contem "$out" "parceiro dono reserva" "teste pós-aplicação exercita a reserva do parceiro dono"
eq "$(SALDO "$PB")" "$ANTES" "o teste pós-aplicação não deixa consumo"
# controle negativo: abrir EXECUTE para anon tem de virar ✘
psql_ -d sandbox -c "grant execute on function public.enriquecer_saldo() to anon"
contem "$(psql_ -d sandbox -f "$TESTE235" 2>&1 || true)" "✘  4 RPCs de login: authenticated e service_role executam" "controle: grant para anon é acusado"
psql_ -d sandbox -c "revoke execute on function public.enriquecer_saldo() from anon"

# =====================================================================================================
# Rollback e reaplicação
# =====================================================================================================
rollback_de "$SQL235" | psql_ -d sandbox >/dev/null
eq "$(val "select count(*) from pg_proc where pronamespace = 'public'::regnamespace and proname in ('carteira_incidente_detalhe','carteira_consultas_pagamento','enriquecer_saldo','enriquecer_reservar','enriquecer_estornar','_carteira_tem_incidente','_carteira_tem_depre','_enriquecer_limite','_enriquecer_usados_mes')")" "0" "rollback remove as 9 funções"
eq "$(val "select (to_regclass('public.enriquecer_consumo') is null)::text || (select count(*) from information_schema.columns where table_name = 'usuarios_limites' and column_name = 'max_enriquecer_mes')")" "true0" "rollback remove tabela e coluna"
teste_ok "$SQL221_2" "FOR-221 TESTE" "for221_2 depois do rollback"
saida="$(psql_ -d sandbox -f "$SQL235" 2>&1)" || { echo "$saida"; falha "reaplicar depois do rollback falhou"; }
teste_ok "$TESTE235" "FOR-235 TESTE" "teste pós-aplicação depois de reaplicar"

echo
echo "FOR-235 sandbox: tudo ok"
