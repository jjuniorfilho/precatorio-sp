#!/usr/bin/env bash
#
# FOR-226 (FOR-220 · Módulo Carteira, fase 3) — valida num Postgres local descartável:
#   sql/2026-11-28_for220_3_grid_p_carteira_id.sql
#   sql/2026-11-28_for220_4_merges_repontam_carteira.sql
#   sql/2026-11-28_for220_3e4_teste_pos_aplicacao.sql
#   sql/2026-11-28_for221_2_teste_pos_aplicacao.sql (ajustado para a classe admin_ou_parceiro)
#
# Reproduz a ordem de produção: definições VIVAS (sql/sandbox/for226_live_defs, md5 conferido contra prod) →
# FOR-221 (arquivo real, modo sandbox) → FOR-222 SQL 1 e 2 (arquivos reais) → FOR-226 SQL 3 e 4.
#
# Cobre: pré-requisitos e drift; ramo sem carteira idêntico (texto do SQL dinâmico gerado + resultado, versão
# viva × nova lado a lado); carteira (avulsos ∪ processo inteiro, incidente criado depois, sem duplicata,
# filtros, vazia); papéis (parceiro dono/alheio, admin, service_role, crawler, sem papel, anon); merges
# (repontar, dedupe, real ausente, nada órfão, cascade, controle negativo com o merge vivo); teste da FOR-221 e
# teste pós-aplicação; idempotência; ROLLBACK extraído do cabeçalho de cada arquivo; reaplicação.
#
# NÃO toca produção. Requer PostgreSQL 15+. Uso: sql/sandbox/for226_validate_local.sh
set -euo pipefail

PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@15/bin}"
PORT="${PORT_SANDBOX:-54364}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIVE="$ROOT/sql/sandbox/for226_live_defs"
SQL221_1="$ROOT/sql/2026-11-28_for221_1_revoke_e_guards.sql"
SQL221_2="$ROOT/sql/2026-11-28_for221_2_teste_pos_aplicacao.sql"
SQL1="$ROOT/sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql"
SQL2="$ROOT/sql/2026-11-28_for220_2_carteiras_rpcs.sql"
SQL3="$ROOT/sql/2026-11-28_for220_3_grid_p_carteira_id.sql"
SQL4="$ROOT/sql/2026-11-28_for220_4_merges_repontam_carteira.sql"
TESTE="$ROOT/sql/2026-11-28_for220_3e4_teste_pos_aplicacao.sql"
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

U_ADMIN=00000000-0000-0000-0000-0000000000a1
U_B=00000000-0000-0000-0000-0000000000b1      # parceiro B (dono das carteiras de teste)
U_C=00000000-0000-0000-0000-0000000000c1      # parceiro C (outro dono)
U_CRAWL=00000000-0000-0000-0000-0000000000e1
claims() { printf '{"sub":"%s","role":"authenticated","app_metadata":{"role":"%s"}}' "$1" "$2"; }
ADMIN="$(claims $U_ADMIN admin)"
PB="$(claims $U_B parceiro)"
PC="$(claims $U_C parceiro)"
CRAWLER="$(claims $U_CRAWL crawler)"
SEMP='{"sub":"00000000-0000-0000-0000-0000000000d1","role":"authenticated","app_metadata":{"provider":"email"}}'
ANON='{"role":"anon"}'
SERVICE='{"role":"service_role"}'
# try <papel> <claims> <sql> → ok | negado | forbidden | erro <sqlstate>: <msg>
try() { val "select sb.try('$1', '$2', \$q\$$3\$q\$)"; }
# como <claims> <sql> → resultado da consulta executada como authenticated com esses claims
como() { psql_ -d sandbox -At -c "begin" -c "set local role authenticated" -c "set local request.jwt.claims = '$1'" -c "$2" -c "commit"; }
rollback_de() { sed -n '/^-- ROLLBACK-BEGIN$/,/^-- ROLLBACK-END$/p' "$1" | sed '1d;$d' | sed 's/^-- //'; }

B_OLD="text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,integer,integer,text,integer,boolean,date,date,boolean,text,text,date,date,text,text"
C_OLD="text,text,text,text,text,text,text,bigint,bigint,boolean,text,date,date,text,integer,boolean,date,date,boolean,text,text,date,date,text,text"

"$PGBIN/initdb" -D "$TMP/data" --auth=trust -U postgres >/dev/null
"$PGBIN/pg_ctl" -D "$TMP/data" -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" -l "$TMP/pg.log" -w start >/dev/null
psql_ -c "CREATE DATABASE sandbox" postgres

# =====================================================================================================
# Papéis, default privileges, auth.* como no Supabase; tabelas com as colunas usadas pelas funções
# =====================================================================================================
psql_ -d sandbox <<'EOF'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
GRANT anon, authenticated, service_role TO postgres;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;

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
CREATE TABLE auth.users (id uuid PRIMARY KEY, email text, raw_app_meta_data jsonb DEFAULT '{}');
INSERT INTO auth.users (id, email, raw_app_meta_data) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'admin@x',    '{"role":"admin"}'),
  ('00000000-0000-0000-0000-0000000000b1', 'b@x',        '{"role":"parceiro"}'),
  ('00000000-0000-0000-0000-0000000000c1', 'c@x',        '{"role":"parceiro"}'),
  ('00000000-0000-0000-0000-0000000000e1', 'crawler@x',  '{"role":"crawler"}');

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
EOF
ok "schema mínimo (papéis/default ACL/auth.* como no Supabase; tabelas da grid e dos merges)"

# =====================================================================================================
# Definições vivas (prod, 2026-11-28, já com o guard da FOR-221)
# =====================================================================================================
for f in _where_processo_incidente_21 buscar_processos_incidente contar_processos_incidente \
         partes_passivas_mais_comuns partes_passivas_buscar merge_legado_processo \
         merge_legado_processo_para_cumprimento merge_legado_cumprimento_para_principal merge_legado_incidente; do
  # check_function_bodies=off: as funções sql já trazem o guard da FOR-221, cujo helper só nasce no passo seguinte
  { echo "set check_function_bodies = off;"; cat "$LIVE/$f.sql"; echo ";"; } | psql_ -d sandbox >/dev/null
done
# md5(prosrc) de produção (sql/sandbox/for226_live_defs/README.md): o texto carregado é o de prod
eq "$(val "select string_agg(proname || '=' || md5(prosrc), ',' order by proname) from pg_proc
             where pronamespace = 'public'::regnamespace and proname <> '_where_processo_incidente'")" \
   "buscar_processos_incidente=55db9c7bf4204a3dc8d9f9f86350cd4e,contar_processos_incidente=4696903ca6b06563d22dd8a0898cf255,merge_legado_cumprimento_para_principal=6ac58c7897626c57f7522509a36e64d0,merge_legado_incidente=41da182065b1133c06c70746a31ad8d6,merge_legado_processo=39070ea38ec6add6964b2ad9e4621d02,merge_legado_processo_para_cumprimento=34114f27bf9c58334701c4cbd5010d60,partes_passivas_buscar=dddff073cb3d69c5f38386396724d6ad,partes_passivas_mais_comuns=47390431892e9de233058cc2366a395c" \
   "definições vivas carregadas: md5(prosrc) idêntico ao de produção nas 8"

# FOR-221 real (helpers, classificação, ACL; o guard já está no texto vivo e não é reinjetado)
PGOPTIONS='-c for221.sandbox=on' psql_ -d sandbox -f "$SQL221_1" >/dev/null 2>&1 || falha "FOR-221 (arquivo 1) falhou no sandbox"
eq "$(val "select md5(prosrc) from pg_proc where proname='buscar_processos_incidente'")" "55db9c7bf4204a3dc8d9f9f86350cd4e" "FOR-221 não alterou o texto vivo (guard já presente)"
eq "$(val "select string_agg(proacl::text, ' ' order by proname) from pg_proc where proname in ('buscar_processos_incidente','merge_legado_processo')")" \
   "{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres} {postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}" \
   "ACL igual à de prod depois da FOR-221"

# ---- Fixture de dados -------------------------------------------------------------------------------
psql_ -d sandbox <<'EOF'
INSERT INTO processos (id, processo_codigo, cnj, cnj_normalizado, ente_nome, ente_esfera, last_crawled_at) VALUES
  ('10000000-0000-0000-0000-000000000001', 'P1', '0000001-00.2020.8.26.0053', '00000010020208260053', 'ESTADO DE SAO PAULO', 'estadual', '2026-11-20'),
  ('10000000-0000-0000-0000-000000000002', 'P2', '0000002-00.2020.8.26.0053', '00000020020208260053', 'MUNICIPIO DE SAO PAULO', 'municipal', null),
  ('10000000-0000-0000-0000-000000000003', 'P3', '0000003-00.2020.8.26.0053', '00000030020208260053', 'ESTADO DE SAO PAULO', 'estadual', '2026-10-01'),
  ('10000000-0000-0000-0000-000000000004', 'P4', '0000004-00.2020.8.26.0053', '00000040020208260053', 'OUTRO', 'estadual', null);
UPDATE processos SET flag_sp = false WHERE processo_codigo = 'P4';
INSERT INTO incidentes (id, processo_id, processo_codigo, numero_incidente, numero_depre, valor_acao, valor_depre, fase, macrofase,
                        status, tipo_previsto, elegivel, ano_oc, data_oficio_expedido, oficio_rejeitado, segredo_justica,
                        em_cumprimento_real, cessao_credito, fase_desde) VALUES
  ('20000000-0000-0000-0000-0000000001a1', '10000000-0000-0000-0000-000000000001', 'I1a', '0000001-00.2020.8.26.0053/01', '0010001-00.2021.8.26.0500', 1000, null, 'oc', 'precatorio', 'ativo', 'precatorio', true,  2024, '2026-11-10', false, null,  true,  null,  '2026-01-01'),
  ('20000000-0000-0000-0000-0000000001b1', '10000000-0000-0000-0000-000000000001', 'I1b', '0000001-00.2020.8.26.0053/02', null,                        500,  null, 'execucao', 'direito', 'ativo', 'rpv', false, null, null,         null,  null,  false, true,  '2025-06-01'),
  ('20000000-0000-0000-0000-0000000002a1', '10000000-0000-0000-0000-000000000002', 'I2a', '0000002-00.2020.8.26.0053/01', '0020001-00.2021.8.26.0500', 300,  700,  'oc', 'precatorio', 'ativo', 'precatorio', true,  2025, '2026-11-15', true,  null,  true,  false, '2026-02-01'),
  ('20000000-0000-0000-0000-0000000002b1', '10000000-0000-0000-0000-000000000002', 'I2b', '0000002-00.2020.8.26.0053/02', null,                        null, null, 'execucao', 'direito', 'ativo', 'rpv', null,  null, null,         null,  null,  false, null,  null),
  ('20000000-0000-0000-0000-0000000003a1', '10000000-0000-0000-0000-000000000003', 'I3a', '0000003-00.2020.8.26.0053/01', '0030001-00.2021.8.26.0500', 200,  null, 'oc', 'precatorio', 'pago', 'precatorio', true,  2023, '2025-01-10', false, true,  true,  null,  '2025-01-10'),
  ('20000000-0000-0000-0000-0000000004a1', '10000000-0000-0000-0000-000000000004', 'I4a', '0000004-00.2020.8.26.0053/01', null,                        9999, null, 'oc', 'precatorio', 'ativo', 'precatorio', true,  2024, null,         null,  null,  true,  null,  null);
INSERT INTO partes (incidente_id, processo_id, papel, nome, advogado_nome, oab, oab_normalizada) VALUES
  ('20000000-0000-0000-0000-0000000001a1', '10000000-0000-0000-0000-000000000001', 'ativa',   'FULANO', 'DR. ADV', 'SP 123', 'SP123'),
  ('20000000-0000-0000-0000-0000000002a1', '10000000-0000-0000-0000-000000000002', 'ativa',   'BELTRANO', 'DRA. OUTRA', null, null),
  (null,                                   '10000000-0000-0000-0000-000000000001', 'passiva', 'ESTADO DE SAO PAULO', null, null, null),
  (null,                                   '10000000-0000-0000-0000-000000000003', 'passiva', 'ESTADO DE SAO PAULO', null, null, null),
  (null,                                   '10000000-0000-0000-0000-000000000002', 'passiva', 'MUNICIPIO DE SAO PAULO', null, null, null);
INSERT INTO precatorios VALUES ('0010001-00.2021.8.26.0500', 800), ('0020001-00.2021.8.26.0500', 150);
INSERT INTO precatorios_pagamentos VALUES ('0010001-00.2021.8.26.0500', 100);
INSERT INTO djen_depre VALUES ('00100010020218260500', 'TITULAR 1', '12345678900', true), ('00200010020218260500', 'TITULAR 2', null, false);
INSERT INTO andamentos (incidente_id, data) VALUES ('20000000-0000-0000-0000-0000000001a1', '2026-11-01');
INSERT INTO crawler_queue (processo_codigo, status) VALUES ('0000001-00.2020.8.26.0053', 'concluido');
REFRESH MATERIALIZED VIEW mv_partes_passivas_mais_comuns;
EOF
ok "fixture: 4 processos (1 fora de SP), 6 incidentes, partes/precatórios/djen/andamentos/fila"

# ---- for221_2 antes de tudo (baseline) ---------------------------------------------------------------
out=$(psql_ -d sandbox -f "$SQL221_2" 2>&1 || true)
grep -q "FOR-221 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "for221_2 (baseline) reportou falhas"; }
grep -q "parceiro .*contar_processos_incidente *forbidden" <<<"$out" || { echo "$out"; falha "baseline: parceiro deveria ser forbidden"; }
ok "for221_2 baseline (FOR-221 só): 0 falhas, parceiro forbidden na grid"

# =====================================================================================================
echo "== pré-requisitos e drift =="
# =====================================================================================================
saida="$(psql_ -d sandbox -f "$SQL3" 2>&1 || true)"
contem "$saida" "FOR-222 não aplicada" "SQL 3 sem a FOR-222 aborta com mensagem clara"
eq "$(val "select to_regprocedure('public.assert_admin_or_parceiro()') is null and to_regprocedure('public.buscar_processos_incidente($B_OLD)') is not null")" "t" "… e não muda nada"

psql_ -d sandbox -f "$SQL1" >/dev/null
psql_ -d sandbox -f "$SQL2" >/dev/null
ok "FOR-222 SQL 1 e 2 aplicados (arquivos reais)"

# drift: alguém mudou a função por fora → aborta sem sobrescrever
psql_ -d sandbox -c "$(sed 's/order by n_processos desc/order by n_processos desc  -- mudança externa/' "$LIVE/partes_passivas_buscar.sql")"
saida="$(psql_ -d sandbox -f "$SQL3" 2>&1 || true)"
contem "$saida" "partes_passivas_buscar(text,integer) mudou desde 2026-11-28" "SQL 3: drift detectado (partes_passivas_buscar alterada por fora)"
eq "$(val "select to_regprocedure('public.assert_admin_or_parceiro()') is null")" "t" "… transação desfeita"
{ cat "$LIVE/partes_passivas_buscar.sql"; echo ";"; } | psql_ -d sandbox >/dev/null
psql_ -d sandbox -c "$(sed 's/  delete from processos where id = p_legado_id;/  delete from processos where id = p_legado_id; -- mudança externa/' "$LIVE/merge_legado_processo.sql")"
saida="$(psql_ -d sandbox -f "$SQL4" 2>&1 || true)"
contem "$saida" "merge_legado_processo(uuid,uuid) mudou desde 2026-11-28" "SQL 4: drift detectado (merge alterado por fora)"
{ cat "$LIVE/merge_legado_processo.sql"; echo ";"; } | psql_ -d sandbox >/dev/null
eq "$(val "select count(*) from pg_proc where pronamespace='public'::regnamespace and proname in ('partes_passivas_buscar','merge_legado_processo') and md5(prosrc) in ('dddff073cb3d69c5f38386396724d6ad','39070ea38ec6add6964b2ad9e4621d02')")" "2" "definições vivas restauradas após os testes de drift"

# ---- snapshot pré-apply + cópias instrumentadas da versão VIVA (guardam o SQL dinâmico gerado) ------
psql_ -d sandbox <<EOF
CREATE TABLE sb.pre AS
  SELECT p.oid::regprocedure::text AS fn, p.proname, p.prosrc, md5(pg_get_functiondef(p.oid)) AS def_md5,
         (SELECT array_agg(x::text ORDER BY x::text) FROM unnest(coalesce(p.proacl, acldefault('f', p.proowner))) x) AS acl
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('buscar_processos_incidente','contar_processos_incidente','partes_passivas_mais_comuns',
                       'partes_passivas_buscar','merge_legado_processo','merge_legado_processo_para_cumprimento',
                       'merge_legado_cumprimento_para_principal','merge_legado_incidente');
CREATE TABLE sb.pre_classe AS SELECT nome, classe, motivo FROM for221_backup.classificacao;
DO \$\$ BEGIN
  EXECUTE replace(replace(pg_get_functiondef('public.buscar_processos_incidente($B_OLD)'::regprocedure),
    'FUNCTION public.buscar_processos_incidente(', 'FUNCTION sb.buscar_old('),
    'return query execute v_sql;', 'perform set_config(''sb.v_sql'', v_sql, false); return query execute v_sql;');
  EXECUTE replace(replace(pg_get_functiondef('public.contar_processos_incidente($C_OLD)'::regprocedure),
    'FUNCTION public.contar_processos_incidente(', 'FUNCTION sb.contar_old('),
    'execute v_sql into v_count;', 'perform set_config(''sb.v_sql'', v_sql, false); execute v_sql into v_count;');
END \$\$;
EOF
ok "snapshot das 8 definições vivas + cópias instrumentadas sb.buscar_old/sb.contar_old"

# ---- controle negativo: com o merge VIVO, o item da carteira some em silêncio --------------------------
eq "$(echo "$(psql_ -d sandbox -At <<'EOF'
begin;
insert into processos (id, processo_codigo) values ('30000000-0000-0000-0000-00000000000a', 'LEGADO-X'), ('30000000-0000-0000-0000-00000000000b', 'REAL-X');
insert into carteiras (id, owner_id, nome) values ('40000000-0000-0000-0000-0000000000ff', '00000000-0000-0000-0000-0000000000b1', 'controle');
insert into carteira_itens (carteira_id, tipo, processo_id) values ('40000000-0000-0000-0000-0000000000ff', 'processo', '30000000-0000-0000-0000-00000000000a');
select public.merge_legado_processo('30000000-0000-0000-0000-00000000000a', '30000000-0000-0000-0000-00000000000b');
select count(*) from carteira_itens where carteira_id = '40000000-0000-0000-0000-0000000000ff';
rollback;
EOF
)" | tail -1)" "0" "controle negativo: merge VIVO apaga o item da carteira (0 itens depois do merge)"

# =====================================================================================================
echo "== apply SQL 3 e SQL 4 (2x cada = idempotência) =="
# =====================================================================================================
defs() { val "select string_agg(p.oid::regprocedure::text || md5(pg_get_functiondef(p.oid)) || coalesce(p.proacl::text, ''), ',' order by p.oid::regprocedure::text) from pg_proc p where pronamespace='public'::regnamespace"; }
psql_ -d sandbox -f "$SQL3" 2>&1 | grep -E "NOTICE|ERRO|ERROR" | sed 's/^/    | /' || true
psql_ -d sandbox -f "$SQL4" 2>&1 | grep -E "NOTICE|ERRO|ERROR" | sed 's/^/    | /' || true
m1=$(defs); c1=$(val "select count(*) || '/' || string_agg(nome || classe, ',' order by nome) from for221_backup.classificacao")
psql_ -d sandbox -f "$SQL3" >/dev/null 2>&1 || falha "2º apply do SQL 3 falhou"
psql_ -d sandbox -f "$SQL4" >/dev/null 2>&1 || falha "2º apply do SQL 4 falhou"
psql_ -d sandbox -f "$SQL3" >/dev/null 2>&1 || falha "3º apply do SQL 3 (depois do SQL 4) falhou"
m2=$(defs); [[ "$m2" == "$m1" ]] || { diff <(tr "," "\n" <<<"$m1") <(tr "," "\n" <<<"$m2"); falha "reaplicação mudou definição/ACL de alguma função"; }
[[ "$(val "select count(*) || '/' || string_agg(nome || classe, ',' order by nome) from for221_backup.classificacao")" == "$c1" ]] || falha "reaplicação mudou a classificação"
ok "SQL 3 aplicado 3x e SQL 4 2x sem erro (idempotente)"
eq "$(val "select count(*) from for221_backup.for226_funcoes where position('FOR-226' in prosrc) > 0")" "0" "backup guarda só as versões ANTERIORES à FOR-226 mesmo após reaplicar"
eq "$(val "select count(*) from for221_backup.for226_funcoes")" "8" "backup: 8 definições (4 da grid/combos + 4 merges)"
eq "$(val "select count(*) from for221_backup.for226_funcoes b join sb.pre p on p.prosrc = b.prosrc")" "8" "backup = definições vivas (prosrc)"
eq "$(val "select to_regprocedure('public.buscar_processos_incidente($B_OLD)') is null and to_regprocedure('public.contar_processos_incidente($C_OLD)') is null")" "t" "assinaturas antigas removidas (sem overload)"
eq "$(val "select count(*) from pg_proc where pronamespace='public'::regnamespace and proname in ('buscar_processos_incidente','contar_processos_incidente')")" "2" "1 buscar + 1 contar"
eq "$(val "select (select substring(def from 'RETURNS TABLE\([^)]*\)') from for221_backup.for226_funcoes where nome='buscar_processos_incidente') = substring(pg_get_functiondef('public.buscar_processos_incidente($B_OLD,uuid)'::regprocedure) from 'RETURNS TABLE\([^)]*\)')")" "t" "RETURNS TABLE de buscar idêntico ao vivo"
eq "$(val "select pg_get_function_result('public.contar_processos_incidente($C_OLD,uuid)'::regprocedure)")" "bigint" "contar continua returns bigint"
eq "$(val "select string_agg(classe||'='||n, ',' order by classe) from (select classe, count(*) n from for221_backup.classificacao group by 1) x")" \
   "admin=23,admin_ou_parceiro=4,fechada=55,helper=6,worker=27" "classificação: 4 funções em admin_ou_parceiro + 2 helpers novos"

# drift na REAPLICAÇÃO: função já da FOR-226 alterada por fora (mantendo o marcador) → reaplicar aborta
psql_ -d sandbox -c "$(val "select pg_get_functiondef('public.partes_passivas_buscar(text,integer)'::regprocedure)" | sed 's/order by n_processos desc/order by n_processos desc  -- mudança externa/')"
saida="$(psql_ -d sandbox -f "$SQL3" 2>&1 || true)"
contem "$saida" "mudou desde 2026-11-28" "SQL 3 reaplicado sobre versão FOR-226 alterada por fora (marcador mantido): aborta"
psql_ -d sandbox -c "$(val "select pg_get_functiondef('public.merge_legado_incidente(uuid,uuid)'::regprocedure)" | sed 's/  delete from partes     where/  delete from partes  where/')"
saida="$(psql_ -d sandbox -f "$SQL4" 2>&1 || true)"
contem "$saida" "merge_legado_incidente(uuid,uuid) mudou desde 2026-11-28" "SQL 4 reaplicado sobre versão FOR-226 alterada por fora: aborta"
# restaura as versões FOR-226 a partir do próprio arquivo (só os CREATE das duas funções)
python3 - "$SQL3" "$SQL4" > "$TMP/restaura.sql" <<'PY'
import re, sys
for f, nome in ((sys.argv[1], 'partes_passivas_buscar'), (sys.argv[2], 'merge_legado_incidente')):
    s = open(f).read()
    print(re.search(r'CREATE OR REPLACE FUNCTION public\.' + nome + r'\(.*?\$function\$;\n', s, re.S).group(0))
PY
psql_ -d sandbox -f "$TMP/restaura.sql" >/dev/null
psql_ -d sandbox -f "$SQL3" >/dev/null 2>&1 || falha "reapply do SQL 3 após restaurar falhou"
psql_ -d sandbox -f "$SQL4" >/dev/null 2>&1 || falha "reapply do SQL 4 após restaurar falhou"
[[ "$(defs)" == "$m1" ]] || falha "restauração não voltou ao estado aplicado"
ok "versões FOR-226 restauradas; reaplicação volta a passar"

# ---- O texto novo = texto vivo + só os trechos esperados ---------------------------------------------
# diff do corpo vivo × novo: só pode sair a linha do guard da FOR-221; só podem entrar o guard novo, a
# declaração de v_ids e o bloco "if p_carteira_id is not null ... end if;" (+ linha em branco)
corpo_diff() {
  diff <(val "select prosrc from sb.pre where proname = '$1'") <(val "select prosrc from pg_proc where proname = '$1'") | grep '^[<>]' || true
}
for fn in buscar_processos_incidente contar_processos_incidente; do
  d="$(corpo_diff $fn)"
  echo "$d" | sed "s/^/    | $fn /"
  eq "$(grep -c '^<' <<<"$d")|$(grep '^<' <<<"$d")" "1|<   perform public.assert_admin(); /* FOR-221 guard */" "$fn: única linha removida do corpo vivo é o guard da FOR-221"
  # reverte à mão: tira o bloco (do comentário "FOR-226: grid restrita" até o 1º "end if;" depois do "if p_carteira_id")
  # + a linha em branco seguinte, tira v_ids, volta o guard → tem de dar o corpo vivo exato
  revertido=$(val "select prosrc from pg_proc where proname = '$fn'" | awk '
    /^  -- FOR-226: grid restrita/ { skip = 1 }
    skip && /^  if p_carteira_id is not null then$/ { inif = 1 }
    skip { if (inif && $0 == "  end if;") { skip = 0; inif = 0; drop_blank = 1 } ; next }
    drop_blank && $0 == "" { drop_blank = 0; next }
    { drop_blank = 0 }
    /^  v_ids uuid\[\];   -- FOR-226: incidentes da carteira \(p_carteira_id\)$/ { next }
    { sub(/perform public\.assert_admin_or_parceiro\(\); \/\* FOR-226 guard \*\//, "perform public.assert_admin(); /* FOR-221 guard */"); print }')
  [[ "$revertido" == "$(val "select prosrc from sb.pre where proname = '$fn'")" ]] \
    && ok "$fn: corpo novo sem o bloco 'if p_carteira_id', sem v_ids e com o guard antigo = corpo vivo exato (ramo nulo intocado)" \
    || { diff <(echo "$revertido") <(val "select prosrc from sb.pre where proname = '$fn'"); falha "$fn: corpo novo difere do vivo fora do bloco da carteira"; }
done
eq "$(val "select count(*) from pg_proc p join sb.pre s on s.proname = p.proname where p.proname like 'partes_passivas%'
  and replace(p.prosrc, 'select public.assert_admin_or_parceiro(); /* FOR-226 guard */', 'select public.assert_admin(); /* FOR-221 guard */') = s.prosrc
  and (select lanname from pg_language where oid = p.prolang) = 'sql'")" "2" "partes_passivas_*: só a linha do guard mudou (continuam language sql)"
eq "$(val "select count(*) from pg_proc p join sb.pre s on s.proname = p.proname where p.proname like 'merge_legado%'
  and s.acl = (select array_agg(x::text order by x::text) from unnest(coalesce(p.proacl, acldefault('f', p.proowner))) x)
  and position('perform public.assert_admin_or_crawler(); /* FOR-221 guard */' in p.prosrc) > 0")" "4" "merges: ACL e guard da FOR-221 preservados"

# ---- ACL ----------------------------------------------------------------------------------------------
eq "$(val "select string_agg(proname||':'||has_function_privilege('anon',oid,'execute')::text||has_function_privilege('authenticated',oid,'execute')::text||has_function_privilege('service_role',oid,'execute')::text, ' ' order by proname)
             from pg_proc where pronamespace='public'::regnamespace and proname in ('buscar_processos_incidente','contar_processos_incidente','partes_passivas_mais_comuns','partes_passivas_buscar','assert_admin_or_parceiro','_carteira_incidente_ids')")" \
   "_carteira_incidente_ids:falsefalsetrue assert_admin_or_parceiro:falsefalsetrue buscar_processos_incidente:falsetruetrue contar_processos_incidente:falsetruetrue partes_passivas_buscar:falsetruetrue partes_passivas_mais_comuns:falsetruetrue" \
   "EXECUTE: 4 RPCs só authenticated/service_role; helpers só service_role"

# ---- teste pós-aplicação SEM carteira (caso de prod hoje) -----------------------------------------------
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
echo "$out" | sed -n '/FOR-226 TESTE/,$p' | sed 's/^/    | /'
grep -q "FOR-226 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "teste pós-aplicação (sem carteira) reportou falhas"; }
grep -q "nenhuma carteira em produção ainda" <<<"$out" || falha "teste pós-aplicação deveria avisar que pulou os casos de conteúdo"
ok "teste pós-aplicação sem carteira: 0 falhas, casos de conteúdo pulados e avisados"

out=$(psql_ -d sandbox -f "$SQL221_2" 2>&1 || true)
grep -q "FOR-221 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "for221_2 depois do SQL 3/4 reportou falhas"; }
grep -q "parceiro .*contar_processos_incidente *ok" <<<"$out" || { echo "$out"; falha "for221_2: parceiro deveria ser ok depois do SQL 3"; }
echo "$out" | grep "varredura do guard" | sed 's/^/    | /'
ok "for221_2 ajustado depois do SQL 3/4: 0 falhas (parceiro ok na grid; varredura cobre admin_ou_parceiro)"

# =====================================================================================================
echo "== carteira =="
# =====================================================================================================
CB1=$(como "$PB" "select public.carteira_criar('B um')" | tail -1)
CB2=$(como "$PB" "select public.carteira_criar('B vazia')" | tail -1)
CC1=$(como "$PC" "select public.carteira_criar('C um')" | tail -1)
como "$PB" "select public.carteira_adicionar('$CB1', array['20000000-0000-0000-0000-0000000001a1']::uuid[], 'incidente')" >/dev/null
como "$PB" "select public.carteira_adicionar('$CB1', array['20000000-0000-0000-0000-0000000002a1']::uuid[], 'processo')" >/dev/null
como "$PB" "select public.carteira_adicionar('$CB1', array['20000000-0000-0000-0000-0000000002b1']::uuid[], 'incidente')" >/dev/null
como "$PB" "select public.carteira_adicionar('$CB1', array['20000000-0000-0000-0000-0000000004a1']::uuid[], 'incidente')" >/dev/null
como "$PC" "select public.carteira_adicionar('$CC1', array['20000000-0000-0000-0000-0000000003a1']::uuid[], 'incidente')" >/dev/null
ok "carteiras criadas pelas RPCs da FOR-222: B um (I1a avulso + processo P2 + I2b avulso + I4a fora de SP), B vazia, C um (I3a)"

eq "$(como "$PB" "select public.contar_processos_incidente(p_carteira_id => '$CB1')" | tail -1)" "3" "parceiro dono: contar = 3 (I1a + I2a/I2b do processo P2; I4a fora de SP continua fora pelo flag_sp)"
eq "$(como "$PB" "select string_agg(numero_incidente, ',' order by numero_incidente) || ' n=' || count(*) || ' distintos=' || count(distinct incidente_id) from public.buscar_processos_incidente(p_carteira_id => '$CB1')" | tail -1)" \
   "0000001-00.2020.8.26.0053/01,0000002-00.2020.8.26.0053/01,0000002-00.2020.8.26.0053/02 n=3 distintos=3" \
   "parceiro dono: buscar = avulso ∪ processo inteiro, sem duplicar I2b (avulso + via processo)"
psql_ -d sandbox -c "insert into incidentes (id, processo_id, processo_codigo, numero_incidente, valor_acao, fase) values ('20000000-0000-0000-0000-0000000002c1', '10000000-0000-0000-0000-000000000002', 'I2c', '0000002-00.2020.8.26.0053/03', 50, 'oc')"
eq "$(como "$PB" "select public.contar_processos_incidente(p_carteira_id => '$CB1')" | tail -1)" "4" "incidente criado DEPOIS de adicionar o processo entra sozinho (4)"
eq "$(como "$PB" "select string_agg(numero_incidente, ',' order by numero_incidente) from public.buscar_processos_incidente(p_carteira_id => '$CB1', p_fase => 'oc')" | tail -1)" \
   "0000001-00.2020.8.26.0053/01,0000002-00.2020.8.26.0053/01,0000002-00.2020.8.26.0053/03" "filtro dentro da carteira: fase=oc"
eq "$(como "$PB" "select public.contar_processos_incidente(p_carteira_id => '$CB1', p_esfera => 'municipal', p_valor_min => 100)" | tail -1)" "1" "filtros combinados dentro da carteira (esfera municipal + valor mínimo)"
eq "$(como "$PB" "select public.contar_processos_incidente(p_carteira_id => '$CB1', p_oficio_de => '2026-11-12')" | tail -1)" "1" "filtro de ofício (janela recente) dentro da carteira"
eq "$(como "$PB" "select string_agg(numero_incidente || ':' || has_more, ',') from public.buscar_processos_incidente(p_carteira_id => '$CB1', p_limit => 2)" | tail -1)" \
   "0000001-00.2020.8.26.0053/01:true,0000002-00.2020.8.26.0053/01:true" "paginação na carteira: ordem por valor e has_more"
eq "$(como "$PB" "select string_agg(numero_incidente, ',') from public.buscar_processos_incidente(p_carteira_id => '$CB1', p_limit => 2, p_offset => 2)" | tail -1)" \
   "0000002-00.2020.8.26.0053/03,0000002-00.2020.8.26.0053/02" "paginação na carteira: 2ª página"
eq "$(como "$PB" "select public.contar_processos_incidente(p_carteira_id => '$CB2')" | tail -1)" "0" "carteira vazia: contar = 0"
eq "$(como "$PB" "select count(*) from public.buscar_processos_incidente(p_carteira_id => '$CB2')" | tail -1)" "0" "carteira vazia: buscar = 0 linhas"
eq "$(como "$PB" "select public.contar_processos_incidente()" | tail -1)" "6" "parceiro sem carteira: grid inteira (6 incidentes SP)"
eq "$(como "$PB" "select public.contar_processos_incidente(p_carteira_id => '$CB1', p_q => '0000002')" | tail -1)" "3" "carteira + busca por número (subquery do _where): só os do processo P2"
eq "$(como "$PB" "select public.contar_processos_incidente(p_carteira_id => '$CB1', p_advogado => 'adv')")$(como "$PB" "select public.contar_processos_incidente(p_carteira_id => '$CB1', p_oab => 'SP 123')" | tail -1)" "11" "carteira + advogado / OAB (exists do _where)"

# carteira grande: um processo com 20 mil incidentes (ente grande) adicionado como processo inteiro
psql_ -d sandbox -c "insert into processos (id, processo_codigo) values ('10000000-0000-0000-0000-0000000000ff', 'PBIG')" \
  -c "insert into incidentes (processo_id, processo_codigo, numero_incidente, valor_acao) select '10000000-0000-0000-0000-0000000000ff', 'BIG-' || g, 'big' || g, g from generate_series(1, 20000) g" \
  -c "analyze incidentes"
CBIG=$(como "$PB" "select public.carteira_criar('B grande')" | tail -1)
como "$PB" "select public.carteira_adicionar('$CBIG', array[(select id from incidentes where processo_codigo = 'BIG-1')]::uuid[], 'processo')" >/dev/null
t0=$(date +%s)
eq "$(como "$PB" "select public.contar_processos_incidente(p_carteira_id => '$CBIG')" | tail -1)" "20000" "carteira grande (processo com 20 mil incidentes): contar"
eq "$(como "$PB" "select count(*) || ':' || bool_and(has_more) || ':' || max(valor_acao) from public.buscar_processos_incidente(p_carteira_id => '$CBIG')" | tail -1)" "50:true:20000" "carteira grande: 1ª página (50, has_more, maior valor primeiro)"
eq "$(como "$PB" "select count(*) || ':' || bool_or(has_more) || ':' || min(valor_acao) from public.buscar_processos_incidente(p_carteira_id => '$CBIG', p_offset => 19990)" | tail -1)" "10:false:1" "carteira grande: última página"
ok "carteira grande: 3 chamadas em $(( $(date +%s) - t0 ))s no sandbox (array de 20 mil ids no SQL gerado)"
eq "$(psql_ -d sandbox -At -c "explain select count(*) from incidentes i join processos p on p.id = i.processo_id where p.flag_sp and i.id = any((select public._carteira_incidente_ids('$CBIG'))::uuid[])" | grep -c 'incidentes_pkey')" "1" "carteira grande: plano usa o PK de incidentes"
psql_ -d sandbox -c "delete from carteiras where id = '$CBIG'" -c "delete from incidentes where processo_id = '10000000-0000-0000-0000-0000000000ff'" -c "delete from processos where id = '10000000-0000-0000-0000-0000000000ff'" -c "analyze incidentes"

echo "--- papéis"
for f in "select public.contar_processos_incidente(p_carteira_id => '$CC1')" "select count(*) from public.buscar_processos_incidente(p_carteira_id => '$CC1')"; do
  eq "$(try authenticated "$PB" "$f")" "forbidden" "parceiro B na carteira de C → forbidden (${f:14:30})"
done
eq "$(try authenticated "$PB" "select public.contar_processos_incidente(p_carteira_id => gen_random_uuid())")" "forbidden" "parceiro: carteira inexistente → forbidden"
eq "$(como "$PC" "select public.contar_processos_incidente(p_carteira_id => '$CC1')" | tail -1)" "1" "parceiro C na própria carteira: ok (1)"
eq "$(como "$ADMIN" "select public.contar_processos_incidente(p_carteira_id => '$CC1')" | tail -1)" "1" "admin na carteira de C: ok"
eq "$(como "$ADMIN" "select count(*) from public.buscar_processos_incidente(p_carteira_id => '$CB1')" | tail -1)" "4" "admin na carteira de B: ok"
eq "$(psql_ -d sandbox -At -c "begin" -c "set local role service_role" -c "set local request.jwt.claims = '$SERVICE'" -c "select public.contar_processos_incidente(p_carteira_id => '$CB1')" -c "commit" | tail -1)" "4" "service_role na carteira: ok (conta como admin, como na FOR-221)"
for who in "crawler:$CRAWLER" "sem papel:$SEMP"; do
  c="${who#*:}"; n="${who%%:*}"
  eq "$(try authenticated "$c" "select public.contar_processos_incidente()")$(try authenticated "$c" "select count(*) from public.buscar_processos_incidente()")$(try authenticated "$c" "select count(*) from public.partes_passivas_mais_comuns(5)")$(try authenticated "$c" "select count(*) from public.partes_passivas_buscar('SAO', 5)")$(try authenticated "$c" "select public.contar_processos_incidente(p_carteira_id => '$CB1')")" \
     "forbiddenforbiddenforbiddenforbiddenforbidden" "$n: as 4 funções (e a grid com carteira) → forbidden"
done
eq "$(try anon "$ANON" "select public.contar_processos_incidente()")$(try anon "$ANON" "select count(*) from public.buscar_processos_incidente()")$(try anon "$ANON" "select count(*) from public.partes_passivas_mais_comuns(5)")$(try anon "$ANON" "select count(*) from public.partes_passivas_buscar('SAO', 5)")" \
   "negadonegadonegadonegado" "anon: as 4 funções → permission denied"
eq "$(como "$PB" "select string_agg(nome || '=' || n_processos, ',' order by nome) from public.partes_passivas_mais_comuns(5)" | tail -1)" "ESTADO DE SAO PAULO=2,MUNICIPIO DE SAO PAULO=1" "parceiro: partes_passivas_mais_comuns"
eq "$(como "$PB" "select string_agg(nome || '=' || n_processos, ',' order by nome) from public.partes_passivas_buscar('MUNIC', 5)" | tail -1)" "MUNICIPIO DE SAO PAULO=1" "parceiro: partes_passivas_buscar"
eq "$(como "$ADMIN" "select count(*) from public.partes_passivas_buscar(null, 5)" | tail -1)" "2" "admin: partes_passivas_buscar"
eq "$(val "select public.contar_processos_incidente()")" "6" "postgres sem JWT (cron/SQL Editor): grid sem carteira ok (is_internal_call)"
eq "$(try postgres '' "select public.contar_processos_incidente(p_carteira_id => '$CB1')")" "forbidden" "postgres sem JWT com carteira: forbidden (mesma regra das RPCs carteira_* da FOR-222: precisa de dono ou admin)"

# =====================================================================================================
echo "== ramo sem carteira: SQL gerado e resultado idênticos à versão VIVA =="
# =====================================================================================================
psql_ -d sandbox <<EOF
DO \$\$ BEGIN
  EXECUTE replace(replace(pg_get_functiondef('public.buscar_processos_incidente($B_OLD,uuid)'::regprocedure),
    'FUNCTION public.buscar_processos_incidente(', 'FUNCTION sb.buscar_new('),
    'return query execute v_sql;', 'perform set_config(''sb.v_sql'', v_sql, false); return query execute v_sql;');
  EXECUTE replace(replace(pg_get_functiondef('public.contar_processos_incidente($C_OLD,uuid)'::regprocedure),
    'FUNCTION public.contar_processos_incidente(', 'FUNCTION sb.contar_new('),
    'execute v_sql into v_count;', 'perform set_config(''sb.v_sql'', v_sql, false); execute v_sql into v_count;');
END \$\$;
EOF
res=$(psql_ -d sandbox -At 2>&1 <<EOF
set request.jwt.claims = '$ADMIN';
DO \$\$
DECLARE
  combos text[] := array[
    '', 'p_fase => ''oc''', 'p_oficio_de => ''2026-11-01''', 'p_oficio_de => ''2025-01-01'', p_oficio_ate => ''2026-12-31''',
    'p_oficio_de => ''2020-01-01''', 'p_q => ''0000002''', 'p_q => ''00''', 'p_q => ''0020001''',
    'p_ente_devedor => ''ESTADO DE SAO PAULO''', 'p_valor_min => 400', 'p_valor_max => 600', 'p_segredo_justica => ''sim''',
    'p_segredo_justica => ''nao''', 'p_oficio_rejeitado => ''sim''', 'p_oficio_rejeitado => ''nao_verificado''',
    'p_acordo_homologado => ''sim''', 'p_acordo_homologado => ''nao_verificado''', 'p_cessao_credito => ''nao_verificado''',
    'p_advogado => ''adv''', 'p_oab => ''sp-123''', 'p_esfera => ''municipal''', 'p_tipo => ''rpv''', 'p_macrofase => ''precatorio''',
    'p_status => ''pago''', 'p_elegivel => true', 'p_ano_oc => 2024', 'p_em_cumprimento => true', 'p_crawleado => false',
    'p_crawler_data_de => ''2026-11-01'', p_crawler_data_ate => ''2026-11-30''', 'p_fase_desde_de => ''2026-01-01''',
    'p_fase => ''oc'', p_valor_min => 100, p_ente_devedor => ''ESTADO DE SAO PAULO'''];
  pag text[] := array['', 'p_limit => 1', 'p_limit => 2, p_offset => 1', 'p_limit => 0', 'p_offset => 10'];
  a text; g text; s_old text; s_new text; h_old text; h_new text; n int := 0; linhas bigint := 0; c_old bigint; c_new bigint;
BEGIN
  FOREACH a IN ARRAY combos LOOP
    FOREACH g IN ARRAY pag LOOP
      EXECUTE format('select coalesce(md5(string_agg(t::text, ''|'')), ''vazio'') || '':'' || count(*) from sb.buscar_old(%s) t',
                     concat_ws(', ', nullif(a, ''), nullif(g, ''))) INTO h_old;
      s_old := current_setting('sb.v_sql');
      EXECUTE format('select coalesce(md5(string_agg(t::text, ''|'')), ''vazio'') || '':'' || count(*) from sb.buscar_new(%s) t',
                     concat_ws(', ', nullif(a, ''), nullif(g, ''))) INTO h_new;
      s_new := current_setting('sb.v_sql');
      IF s_old IS DISTINCT FROM s_new THEN RAISE EXCEPTION 'buscar: SQL gerado diverge em [%] [%]', a, g; END IF;
      IF h_old IS DISTINCT FROM h_new THEN RAISE EXCEPTION 'buscar: resultado diverge em [%] [%]: % x %', a, g, h_old, h_new; END IF;
      linhas := linhas + split_part(h_new, ':', 2)::bigint;
      n := n + 1;
    END LOOP;
    EXECUTE format('select sb.contar_old(%s)', a) INTO c_old; s_old := current_setting('sb.v_sql');
    EXECUTE format('select sb.contar_new(%s)', a) INTO c_new; s_new := current_setting('sb.v_sql');
    IF s_old IS DISTINCT FROM s_new OR c_old IS DISTINCT FROM c_new THEN RAISE EXCEPTION 'contar diverge em [%]', a; END IF;
    n := n + 1;
  END LOOP;
  RAISE NOTICE 'RESUMO % % %', n, linhas, cardinality(combos);
END \$\$;
EOF
)
grep -q "RESUMO" <<<"$res" || { echo "$res"; falha "comparação versão viva × nova falhou"; }
read -r n_cmp n_lin n_combo < <(grep -o 'RESUMO [0-9]* [0-9]* [0-9]*' <<<"$res" | cut -d' ' -f2-)
[[ "$n_lin" -gt 0 ]] || falha "comparação não exercitou nenhuma linha"
ok "ramo sem carteira: $n_cmp chamadas ($n_combo combinações de filtro × 5 paginações + contar) com SQL gerado BYTE A BYTE igual e mesmo resultado ($n_lin linhas comparadas)"
psql_ -d sandbox -At -c "set request.jwt.claims = '$ADMIN'" -c "select count(*) from sb.buscar_new(p_fase => 'oc', p_limit => 1)" -c "select current_setting('sb.v_sql')" | tail -n +2 | head -4 | sed 's/^/    | /'

# Opcional: grava o SQL dinâmico gerado para as buscas de referência (usado no EXPLAIN de produção, só leitura).
# Ramo nulo pela versão VIVA (sb.buscar_old); ramo carteira pela nova, com 3 uuids aleatórios.
if [[ -n "${FOR226_DUMP_DIR:-}" ]]; then
  mkdir -p "$FOR226_DUMP_DIR"
  dump() { psql_ -d sandbox -At -c "set request.jwt.claims = '$ADMIN'" -c "select count(*) from $1" -c "select current_setting('sb.v_sql')" | tail -n +2 > "$FOR226_DUMP_DIR/$2.sql"; }
  dump "sb.buscar_old()" buscar_sem_filtro
  dump "sb.buscar_old(p_fase => 'oc')" buscar_fase_oc
  dump "sb.buscar_old(p_oficio_de => '2026-11-01')" buscar_oficio_desde_20261101
  dump "sb.contar_old()" contar_sem_filtro
  CR=$(como "$ADMIN" "select public.carteira_criar('explain 3 uuids')" | tail -1)
  psql_ -d sandbox -c "insert into carteira_itens (carteira_id, tipo, incidente_id) select '$CR', 'incidente', id from incidentes order by id limit 3"
  dump "sb.buscar_new(p_carteira_id => '$CR')" buscar_carteira_3_ids
  dump "sb.contar_new(p_carteira_id => '$CR')" contar_carteira_3_ids
  psql_ -d sandbox -c "delete from carteiras where id = '$CR'"
  ok "SQL gerado das buscas de referência gravado em $FOR226_DUMP_DIR"
fi

# =====================================================================================================
echo "== merges repontam itens =="
# =====================================================================================================
psql_ -d sandbox <<EOF
INSERT INTO processos (id, processo_codigo) VALUES
  ('50000000-0000-0000-0000-0000000000a1', 'LEGADO-P1'), ('50000000-0000-0000-0000-0000000000a2', 'REAL-P1'),
  ('50000000-0000-0000-0000-0000000000b1', 'LEGADO-P2'), ('50000000-0000-0000-0000-0000000000b2', 'REAL-P2'),
  ('50000000-0000-0000-0000-0000000000c1', 'ATUAL-P3'),  ('50000000-0000-0000-0000-0000000000c2', 'PRINC-P3'),
  ('50000000-0000-0000-0000-0000000000d1', 'AVULSO-PX'),
  ('50000000-0000-0000-0000-0000000000e1', 'LEGADO-P5'),
  ('50000000-0000-0000-0000-0000000000f1', 'LEGADO-P6'), ('50000000-0000-0000-0000-0000000000f2', 'REAL-P6');
INSERT INTO cumprimentos (id, processo_id, processo_codigo) VALUES ('5c000000-0000-0000-0000-0000000000b2', '50000000-0000-0000-0000-0000000000b2', 'CUMPR-P2');
INSERT INTO incidentes (id, processo_id, processo_codigo, numero_incidente) VALUES
  ('60000000-0000-0000-0000-0000000000a1', '50000000-0000-0000-0000-0000000000a1', 'LEGADO-I-A1', 'ia1'),
  ('60000000-0000-0000-0000-0000000000b1', '50000000-0000-0000-0000-0000000000b1', 'LEGADO-I-B1', 'ib1'),
  ('60000000-0000-0000-0000-0000000000c1', '50000000-0000-0000-0000-0000000000c1', 'I-C1', 'ic1'),
  ('60000000-0000-0000-0000-0000000000c3', '50000000-0000-0000-0000-0000000000c1', 'I-C2', 'ic2'),
  ('60000000-0000-0000-0000-0000000000c4', '50000000-0000-0000-0000-0000000000c2', 'I-P3-OUTRO', 'ip3o'),
  ('60000000-0000-0000-0000-0000000000f1', '50000000-0000-0000-0000-0000000000a2', 'LEGADO-I9', 'if1'),
  ('60000000-0000-0000-0000-0000000000f2', '50000000-0000-0000-0000-0000000000a2', 'I-REAL-9', 'if2'),
  ('60000000-0000-0000-0000-0000000000f3', '50000000-0000-0000-0000-0000000000a2', 'LEGADO-I10', 'if3');
-- B um: legados, processo atual (cumprimento→principal), avulso e incidentes legados; datas fixas para conferir created_at
INSERT INTO carteira_itens (carteira_id, tipo, processo_id, created_at) VALUES
  ('$CB1', 'processo', '50000000-0000-0000-0000-0000000000a1', '2026-01-01'), ('$CB1', 'processo', '50000000-0000-0000-0000-0000000000b1', '2026-01-02'),
  ('$CB1', 'processo', '50000000-0000-0000-0000-0000000000c1', '2026-01-03'), ('$CB1', 'processo', '50000000-0000-0000-0000-0000000000d1', '2026-01-04'),
  ('$CB1', 'processo', '50000000-0000-0000-0000-0000000000e1', '2026-01-05');
INSERT INTO carteira_itens (carteira_id, tipo, incidente_id, created_at) VALUES
  ('$CB1', 'incidente', '60000000-0000-0000-0000-0000000000f1', '2026-01-06'), ('$CB1', 'incidente', '60000000-0000-0000-0000-0000000000f3', '2026-01-07'),
  ('$CB1', 'incidente', '60000000-0000-0000-0000-0000000000c1', '2026-02-01');   -- avulso que a conversão também geraria
-- C um: o item REAL já está no destino antes do merge, nos 4 casos
INSERT INTO carteira_itens (carteira_id, tipo, processo_id, created_at) VALUES
  ('$CC1', 'processo', '50000000-0000-0000-0000-0000000000a1', '2026-01-01'), ('$CC1', 'processo', '50000000-0000-0000-0000-0000000000a2', '2026-03-03'),
  ('$CC1', 'processo', '50000000-0000-0000-0000-0000000000c1', '2026-01-01'), ('$CC1', 'processo', '50000000-0000-0000-0000-0000000000c2', '2026-03-03'),
  ('$CC1', 'processo', '50000000-0000-0000-0000-0000000000b1', '2026-01-01'), ('$CC1', 'processo', '50000000-0000-0000-0000-0000000000b2', '2026-03-03');
INSERT INTO carteira_itens (carteira_id, tipo, incidente_id, created_at) VALUES
  ('$CC1', 'incidente', '60000000-0000-0000-0000-0000000000f1', '2026-01-01'), ('$CC1', 'incidente', '60000000-0000-0000-0000-0000000000f2', '2026-03-03'),
  ('$CC1', 'incidente', '60000000-0000-0000-0000-0000000000c1', '2026-03-03');
-- limite de itens do parceiro B já estourado: a conversão do merge (ação do sistema) não pode falhar por isso
INSERT INTO usuarios_limites (user_id, max_itens) VALUES ('$U_B', 1);
EOF
itens() { val "select string_agg(coalesce(p.processo_codigo, i.processo_codigo), ',' order by coalesce(p.processo_codigo, i.processo_codigo)) from carteira_itens ci left join processos p on p.id = ci.processo_id left join incidentes i on i.id = ci.incidente_id where ci.carteira_id = '$1' and coalesce(p.processo_codigo, i.processo_codigo) !~ '^(P[0-9]|I[0-9])'"; }
desde() { val "select to_char(ci.created_at, 'YYYY-MM-DD') from carteira_itens ci left join processos p on p.id = ci.processo_id left join incidentes i on i.id = ci.incidente_id where ci.carteira_id = '$1' and coalesce(p.processo_codigo, i.processo_codigo) = '$2'"; }
eq "$(itens "$CB1")" "ATUAL-P3,AVULSO-PX,I-C1,LEGADO-I10,LEGADO-I9,LEGADO-P1,LEGADO-P2,LEGADO-P5" "antes: itens de B um (fora os da grid)"
eq "$(itens "$CC1")" "ATUAL-P3,I-C1,I-REAL-9,LEGADO-I9,LEGADO-P1,LEGADO-P2,PRINC-P3,REAL-P1,REAL-P2" "antes: itens de C um (legado e real juntos)"
nB=$(val "select count(*) from carteira_itens where carteira_id = '$CB1'")
contem "$(try authenticated "$PB" "select public.carteira_adicionar('$CB1', array['60000000-0000-0000-0000-0000000000c4']::uuid[], 'incidente')")" "limite_itens" "limite de B estourado ($nB itens, max 1): carteira_adicionar recusa"
eq "$(try authenticated "$CRAWLER" "select public.merge_legado_processo('50000000-0000-0000-0000-0000000000a1', '50000000-0000-0000-0000-0000000000a2')")" "ok" "crawler: merge_legado_processo (real já no destino em C: sem 23505)"
eq "$(try authenticated "$CRAWLER" "select public.merge_legado_processo_para_cumprimento('50000000-0000-0000-0000-0000000000b1', '50000000-0000-0000-0000-0000000000b2', '5c000000-0000-0000-0000-0000000000b2')")" "ok" "crawler: merge_legado_processo_para_cumprimento (idem)"
eq "$(try authenticated "$CRAWLER" "select public.merge_legado_cumprimento_para_principal('50000000-0000-0000-0000-0000000000c1', '50000000-0000-0000-0000-0000000000c2')")" "ok" "crawler: merge_legado_cumprimento_para_principal (idem; B com limite estourado)"
eq "$(try authenticated "$CRAWLER" "select public.merge_legado_incidente('60000000-0000-0000-0000-0000000000f1', '60000000-0000-0000-0000-0000000000f2')")" "ok" "crawler: merge_legado_incidente (idem)"
eq "$(try authenticated "$CRAWLER" "select public.merge_legado_incidente('60000000-0000-0000-0000-0000000000f3', gen_random_uuid())")" "ok" "crawler: merge_legado_incidente com real inexistente (não falha)"
eq "$(try authenticated "$CRAWLER" "select public.merge_legado_processo('50000000-0000-0000-0000-0000000000e1', gen_random_uuid())")" "ok" "crawler: merge_legado_processo com real inexistente e sem incidentes (não falha, como antes)"
eq "$(itens "$CB1")" "AVULSO-PX,I-C1,I-C2,I-REAL-9,REAL-P1,REAL-P2" \
   "B um: legado→real nos 3 merges de legado; cumprimento→principal virou avulsos I-C1/I-C2 (sem PRINC-P3); itens sem real saíram pelo cascade"
eq "$(itens "$CC1")" "I-C1,I-C2,I-REAL-9,PRINC-P3,REAL-P1,REAL-P2" "C um: real que já estava no destino não duplica (1 REAL-P1, 1 REAL-P2, 1 I-REAL-9, 1 I-C1)"
eq "$(como "$PB" "select string_agg(numero_incidente, ',' order by numero_incidente) from public.buscar_processos_incidente(p_carteira_id => '$CB1') where numero_incidente in ('ic1', 'ic2', 'ip3o')" | tail -1)" "ic1,ic2" \
   "grid de B: incidentes que estavam no processo atual, e NÃO o incidente de outro cumprimento do principal (ip3o)"
eq "$(val "select count(*) from carteira_itens where carteira_id = '$CB1'")" "$((nB - 2))" "B: com max_itens=1 já estourado, a conversão inseriu I-C2 mesmo assim (−ATUAL-P3 +I-C2; −LEGADO-P5 e −LEGADO-I10 pelo cascade)"
eq "$(desde "$CB1" REAL-P1)|$(desde "$CB1" REAL-P2)|$(desde "$CB1" I-REAL-9)|$(desde "$CB1" I-C2)|$(desde "$CB1" I-C1)" "2026-01-01|2026-01-02|2026-01-06|2026-01-03|2026-02-01" \
   "created_at: item novo herda a data do legado (REAL-P1, REAL-P2, I-REAL-9; I-C2 herda a do item processo); avulso que já existia mantém a sua (I-C1)"
eq "$(desde "$CC1" REAL-P1)|$(desde "$CC1" REAL-P2)|$(desde "$CC1" I-REAL-9)|$(desde "$CC1" I-C1)" "2026-03-03|2026-03-03|2026-03-03|2026-03-03" "created_at: quando o real já estava no destino, fica a data do destino"

echo "--- corrida real: carteira_adicionar do real em paralelo com o merge"
psql_ -d sandbox -c "insert into carteira_itens (carteira_id, tipo, processo_id) values ('$CB2', 'processo', '50000000-0000-0000-0000-0000000000f1')"
"$PGBIN/psql" -h 127.0.0.1 -p "$PORT" -U postgres -d sandbox -q -c "begin; insert into carteira_itens (carteira_id, tipo, processo_id, created_at) values ('$CB2', 'processo', '50000000-0000-0000-0000-0000000000f2', '2026-04-04'); select pg_sleep(3); commit;" >/dev/null &
bg=$!
sleep 1
t0=$(date +%s)
eq "$(try authenticated "$CRAWLER" "select public.merge_legado_processo('50000000-0000-0000-0000-0000000000f1', '50000000-0000-0000-0000-0000000000f2')")" "ok" \
   "merge esperou a inserção concorrente (não confirmada) do real na mesma carteira e terminou sem 23505"
wait $bg
[[ $(( $(date +%s) - t0 )) -ge 1 ]] && ok "o merge de fato esperou a outra transação ($(( $(date +%s) - t0 ))s)" || falha "o merge não esperou: corrida não exercitada"
eq "$(itens "$CB2")|$(desde "$CB2" REAL-P6)" "REAL-P6|2026-04-04" "corrida: 1 item REAL-P6 (o da transação concorrente), legado removido"

antes=$(itens "$CB1")$(itens "$CC1")
eq "$(try authenticated "$CRAWLER" "select public.merge_legado_processo('50000000-0000-0000-0000-0000000000a1', '50000000-0000-0000-0000-0000000000a2')")$(try authenticated "$CRAWLER" "select public.merge_legado_incidente('60000000-0000-0000-0000-0000000000f1', '60000000-0000-0000-0000-0000000000f2')")$(try authenticated "$CRAWLER" "select public.merge_legado_cumprimento_para_principal('50000000-0000-0000-0000-0000000000c1', '50000000-0000-0000-0000-0000000000c2')")" "okokok" "merge repetido (já reconciliado): no-op sem erro"
eq "$(itens "$CB1")$(itens "$CC1")" "$antes" "merge repetido não mexe nas carteiras"
eq "$(val "select count(*) from carteira_itens ci left join processos p on p.id = ci.processo_id left join incidentes i on i.id = ci.incidente_id where (ci.tipo = 'processo' and p.id is null) or (ci.tipo = 'incidente' and i.id is null)")" "0" "nenhum item órfão"
eq "$(val "select count(*) from processos where processo_codigo like 'LEGADO-P%' or processo_codigo = 'ATUAL-P3'")" "0" "processos legados apagados (resto do merge igual)"
eq "$(val "select processo_id from incidentes where processo_codigo = 'LEGADO-I-A1'")|$(val "select processo_id from incidentes where processo_codigo = 'I-C2'")" \
   "50000000-0000-0000-0000-0000000000a2|50000000-0000-0000-0000-0000000000c2" "incidentes movidos para o real/principal (resto do merge igual)"
eq "$(como "$PB" "select public.contar_processos_incidente(p_carteira_id => '$CB1') >= 4" | tail -1)" "t" "grid da carteira segue funcionando depois dos merges"
psql_ -d sandbox -c "delete from processos where processo_codigo = 'AVULSO-PX'"
eq "$(itens "$CB1")" "I-C1,I-C2,I-REAL-9,REAL-P1,REAL-P2" "FK on delete cascade continua: processo apagado por outro caminho remove o item"
eq "$(try authenticated "$PB" "select public.merge_legado_processo(gen_random_uuid(), gen_random_uuid())")" "forbidden" "parceiro: merges continuam barrados (guard da FOR-221)"
psql_ -d sandbox -c "delete from usuarios_limites where user_id = '$U_B'"

# ---- teste pós-aplicação COM carteira ---------------------------------------------------------------
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
echo "$out" | grep -E "carteira [0-9a-f]{8}|FOR-226 TESTE" | sed 's/^/    | /'
grep -q "FOR-226 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "teste pós-aplicação (com carteira) reportou falhas"; }
grep -q "parceiro alheio *forbidden" <<<"$out" || falha "teste pós-aplicação não exercitou a carteira real"
ok "teste pós-aplicação com carteira: 0 falhas (dono ok, parceiro alheio forbidden, admin ok)"

# =====================================================================================================
echo "== ROLLBACK (extraído do cabeçalho de cada arquivo) =="
# =====================================================================================================
n_itens=$(val "select count(*) from carteira_itens")
rollback_de "$SQL4" | psql_ -d sandbox 2>&1 | grep -E "NOTICE|ERRO|ERROR" || true
rollback_de "$SQL3" | psql_ -d sandbox 2>&1 | grep -E "NOTICE|ERRO|ERROR" || true
psql_ -d sandbox <<'EOF'
CREATE TABLE sb.pos AS
  SELECT p.oid::regprocedure::text AS fn, p.proname, p.prosrc, md5(pg_get_functiondef(p.oid)) AS def_md5,
         (SELECT array_agg(x::text ORDER BY x::text) FROM unnest(coalesce(p.proacl, acldefault('f', p.proowner))) x) AS acl
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('buscar_processos_incidente','contar_processos_incidente','partes_passivas_mais_comuns',
                       'partes_passivas_buscar','merge_legado_processo','merge_legado_processo_para_cumprimento',
                       'merge_legado_cumprimento_para_principal','merge_legado_incidente');
EOF
eq "$(val "select count(*) from sb.pos")|$(val "select count(*) from (select * from sb.pre except select * from sb.pos) x")|$(val "select count(*) from (select * from sb.pos except select * from sb.pre) x")" \
   "8|0|0" "rollback: as 8 funções voltaram com assinatura, prosrc, definição (md5 do pg_get_functiondef) e ACL idênticas às vivas"
eq "$(val "select count(*) from pg_proc where pronamespace='public'::regnamespace and proname in ('buscar_processos_incidente','contar_processos_incidente')")" "2" "rollback: sem overload sobrando"
eq "$(val "select count(*) from pg_proc where proname in ('assert_admin_or_parceiro','_carteira_incidente_ids')")" "0" "rollback: helpers novos removidos"
eq "$(val "select count(*) from (select * from for221_backup.classificacao except select * from sb.pre_classe) x")$(val "select count(*) from (select * from sb.pre_classe except select * from for221_backup.classificacao) x")" "00" "rollback: classificação da FOR-221 igual à anterior"
eq "$(val "select pg_get_constraintdef(oid) from pg_constraint where conname = 'classificacao_classe_check'")" "CHECK ((classe = ANY (ARRAY['admin'::text, 'worker'::text, 'fechada'::text, 'helper'::text])))" "rollback: check da classificação igual ao da FOR-221"
out=$(psql_ -d sandbox -f "$SQL221_2" 2>&1 || true)
grep -q "FOR-221 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "for221_2 depois do rollback reportou falhas"; }
grep -q "parceiro .*contar_processos_incidente *forbidden" <<<"$out" || falha "depois do rollback o parceiro deveria voltar a forbidden"
ok "for221_2 depois do rollback: 0 falhas (parceiro forbidden de novo)"
eq "$(val "select count(*) from carteira_itens")" "$n_itens" "rollback não mexe em dados de carteira"

# ---- Reaplicar depois do rollback ---------------------------------------------------------------------
psql_ -d sandbox -f "$SQL3" >/dev/null 2>&1 || falha "reapply do SQL 3 após rollback falhou"
psql_ -d sandbox -f "$SQL4" >/dev/null 2>&1 || falha "reapply do SQL 4 após rollback falhou"
eq "$(val "select count(*) from for221_backup.for226_funcoes b join sb.pre p on p.prosrc = b.prosrc")" "8" "backup continua com as definições originais após rollback + reapply"
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
grep -q "FOR-226 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "teste pós-aplicação após reapply reportou falhas"; }
out=$(psql_ -d sandbox -f "$SQL221_2" 2>&1 || true)
grep -q "FOR-221 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "for221_2 após reapply reportou falhas"; }
ok "reapply após rollback: teste FOR-226 e for221_2 com 0 falhas"

echo
echo "TODOS OS CENÁRIOS PASSARAM"
