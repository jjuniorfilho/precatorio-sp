#!/usr/bin/env bash
#
# FOR-222 (FOR-220 · Módulo Carteira) — valida os SQL 1 e 2 num Postgres local efêmero:
#   sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql
#   sql/2026-11-28_for220_2_carteiras_rpcs.sql
# Cobre: pré-requisito FOR-221, privilégios/RLS, helpers de papel, isolamento dono×admin, anon/crawler
# barrados, idempotência, mover, limites (incluindo admin na carteira do parceiro), concorrência real entre
# duas sessões (com controle negativo sem o lock) e marcas.
#
# NÃO toca produção. Requer PostgreSQL 15+. Uso: sql/sandbox/for220_validate_local.sh
set -euo pipefail

PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@15/bin}"
PORT="${PORT_SANDBOX:-54362}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SQL1="$ROOT/sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql"
SQL2="$ROOT/sql/2026-11-28_for220_2_carteiras_rpcs.sql"
TMP="$(mktemp -d)"
[[ -x "$PGBIN/initdb" ]] || { echo "ERRO: initdb não encontrado em $PGBIN (defina PGBIN)"; exit 2; }

cleanup() { "$PGBIN/pg_ctl" -D "$TMP/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

psql_() { "$PGBIN/psql" -h 127.0.0.1 -p "$PORT" -U postgres -q -v ON_ERROR_STOP=1 "$@"; }
val() { psql_ -d sandbox -At -c "$1"; }
falha() { echo "✘ $*" >&2; exit 1; }
ok() { echo "✔ $*"; }
eq() { [[ "$1" == "$2" ]] && ok "$3 ($1)" || falha "$3: esperado '$2', veio '$1'"; }
contem() { [[ "$1" == *"$2"* ]] && ok "$3 (${1//$'\n'/ ; })" || falha "$3: esperado conter '$2', veio '$1'"; }

# run <papel_pg> <claims_json> <sql> — uma transação com o papel e o JWT simulados (como o PostgREST faz)
run() { psql_ -d sandbox -At -c "begin" -c "set local role $1" -c "set local request.jwt.claims = '$2'" -c "$3" -c "commit"; }
claims() { printf '{"sub":"%s","role":"authenticated","app_metadata":{"role":"%s"}}' "$1" "$2"; }
# como <uid> <app_role> <sql> → saída; erro_como <uid> <app_role> <sql> → 'OK' ou 'SQLSTATE|mensagem|detail|hint'
como() { run authenticated "$(claims "$1" "$2")" "$3"; }
erro_como() { run authenticated "$(claims "$1" "$2")" "select t.err(\$q\$$3\$q\$)"; }
ANON_C='{"role":"anon"}'
SR_C='{"role":"service_role"}'

"$PGBIN/initdb" -D "$TMP/data" --auth=trust -U postgres >/dev/null
"$PGBIN/pg_ctl" -D "$TMP/data" -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" -l "$TMP/pg.log" -w start >/dev/null
psql_ -c "CREATE DATABASE sandbox" postgres

# ---- Schema mínimo, com os papéis e DEFAULT PRIVILEGES do Supabase (objetos novos em public nascem com ALL
#      para anon/authenticated/service_role — por isso os REVOKE explícitos dos SQL precisam funcionar) ----
psql_ -d sandbox <<'EOF'
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
GRANT anon, authenticated, service_role TO postgres;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

CREATE SCHEMA auth;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
CREATE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS
  $$ SELECT coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
  $$ SELECT nullif(auth.jwt() ->> 'sub', '')::uuid $$;
CREATE TABLE auth.users (id uuid PRIMARY KEY, email text, raw_app_meta_data jsonb DEFAULT '{}');

CREATE TABLE public.processos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_codigo text NOT NULL, cnj text
);
CREATE TABLE public.incidentes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  processo_id uuid NOT NULL REFERENCES public.processos(id), processo_codigo text NOT NULL,
  numero_incidente text, cnj text
);

-- helper de teste: executa como o papel corrente e devolve o erro estruturado (subtransação → rollback do erro)
CREATE SCHEMA t;
GRANT USAGE ON SCHEMA t TO anon, authenticated, service_role;
CREATE FUNCTION t.err(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE s text; m text; d text; h text;
BEGIN
  EXECUTE q;
  RETURN 'OK';
EXCEPTION WHEN others THEN
  GET STACKED DIAGNOSTICS s = RETURNED_SQLSTATE, m = MESSAGE_TEXT, d = PG_EXCEPTION_DETAIL, h = PG_EXCEPTION_HINT;
  RETURN s || '|' || m || '|' || coalesce(d, '') || '|' || coalesce(h, '');
END $$;
GRANT EXECUTE ON FUNCTION t.err(text) TO anon, authenticated, service_role;
EOF
ok "schema mínimo (papéis + default privileges do Supabase, auth.jwt/uid/users, processos, incidentes)"

# =====================================================================================================
# FASE 1 — SQL 1
# =====================================================================================================
echo "== FASE 1: tabelas e helpers =="

saida="$(psql_ -d sandbox -f "$SQL1" 2>&1 || true)"
contem "$saida" "Aplique a FOR-221" "SQL 1 sem is_admin() aborta com mensagem clara"
eq "$(val "select to_regclass('public.carteiras') is null")" "t" "… e não cria nada (transação abortada)"

# Stub FIEL do is_admin()/is_admin_or_crawler() da FOR-221 (sql/2026-11-28_for221_1_revoke_e_guards.sql)
psql_ -d sandbox <<'EOF'
create or replace function public.is_admin() returns boolean language sql stable security definer
set search_path = public as $$
  select coalesce(auth.jwt() ->> 'role', '') = 'service_role'
      or coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'admin'
$$;
create or replace function public.is_admin_or_crawler() returns boolean language sql stable security definer
set search_path = public as $$
  select public.is_admin() or coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'crawler'
$$;
revoke all on function public.is_admin(), public.is_admin_or_crawler() from public, anon, authenticated;
grant execute on function public.is_admin(), public.is_admin_or_crawler() to authenticated, service_role;
EOF
ok "stub da FOR-221 (is_admin/is_admin_or_crawler) criado"

saida="$(psql_ -d sandbox -f "$SQL2" 2>&1 || true)"
contem "$saida" "Aplique o SQL 1" "SQL 2 antes do SQL 1 aborta com mensagem clara"
eq "$(val "select to_regprocedure('public.carteira_listar(uuid,boolean)') is null")" "t" "… e não cria nenhuma RPC"

psql_ -d sandbox -f "$SQL1" >/dev/null
ok "SQL 1 aplicado"

for tb in carteiras carteira_itens usuarios_limites; do
  eq "$(val "select relrowsecurity from pg_class where oid = 'public.$tb'::regclass")" "t" "RLS ligado em $tb"
  eq "$(val "select count(*) from pg_policies where tablename = '$tb'")" "0" "$tb sem policy"
  for r in anon authenticated; do
    eq "$(val "select has_table_privilege('$r','public.$tb','select') or has_table_privilege('$r','public.$tb','insert')
               or has_table_privilege('$r','public.$tb','update') or has_table_privilege('$r','public.$tb','delete')")" \
       "f" "$r sem SELECT/INSERT/UPDATE/DELETE em $tb (apesar do default privileges)"
  done
done
eq "$(val "select has_table_privilege('service_role','public.usuarios_limites','insert')")" "t" \
   "service_role mantém escrita em usuarios_limites (server function da fase 8)"

eq "$(val "select count(*) from pg_indexes where tablename = 'carteira_itens' and indexname in ('carteira_itens_processo_idx','carteira_itens_incidente_idx') and indexdef not like '% WHERE %'")" \
   "2" "índices de processo_id/incidente_id não parciais (servem ao DELETE em cascata das FKs)"
eq "$(val "select has_function_privilege('anon','public.is_parceiro()','execute') or has_function_privilege('anon','public.is_admin_or_parceiro()','execute')")" \
   "f" "anon sem EXECUTE nos helpers de papel"

U_ADM=00000000-0000-0000-0000-0000000000a1
U_ADM2=00000000-0000-0000-0000-0000000000a2
U_PA=00000000-0000-0000-0000-0000000000b1
U_PB=00000000-0000-0000-0000-0000000000b2
U_PC=00000000-0000-0000-0000-0000000000b3
U_PD=00000000-0000-0000-0000-0000000000b4
U_PE=00000000-0000-0000-0000-0000000000b5
U_PM=00000000-0000-0000-0000-0000000000b6
U_PF=00000000-0000-0000-0000-0000000000b7
U_PG=00000000-0000-0000-0000-0000000000b8
# papel forjado em user_metadata (o usuário edita o próprio user_metadata; só app_metadata vale)
FORJ_ADM="$(printf '{"sub":"%s","role":"authenticated","user_metadata":{"role":"admin"}}' "$U_PA")"
FORJ_PAR="$(printf '{"sub":"%s","role":"authenticated","user_metadata":{"role":"parceiro"}}' "$U_PA")"
U_CRW=00000000-0000-0000-0000-0000000000c1

eq "$(como $U_PA parceiro "select public.is_parceiro()")" "t" "is_parceiro() = true com role parceiro"
eq "$(como $U_ADM admin "select public.is_parceiro()")" "f" "is_parceiro() = false com role admin"
eq "$(como $U_ADM admin "select public.is_admin_or_parceiro()")" "t" "is_admin_or_parceiro(): admin"
eq "$(como $U_PA parceiro "select public.is_admin_or_parceiro()")" "t" "is_admin_or_parceiro(): parceiro"
eq "$(como $U_CRW crawler "select public.is_admin_or_parceiro()")" "f" "is_admin_or_parceiro(): crawler barrado"
eq "$(run authenticated '{"role":"authenticated"}' "select public.is_admin_or_parceiro()")" "f" "is_admin_or_parceiro(): logado sem papel barrado"
eq "$(run authenticated "$FORJ_ADM" "select public.is_admin_or_parceiro()")" "f" \
   "papel forjado em user_metadata (editável pelo usuário) não vale"
eq "$(run service_role "$SR_C" "select public.is_admin_or_parceiro()")" "t" "is_admin_or_parceiro(): service_role (admin pela FOR-221)"
contem "$(run anon "$ANON_C" "select t.err('select public.is_admin_or_parceiro()')")" "42501|permission denied" "anon não executa is_admin_or_parceiro()"
contem "$(erro_como $U_PA parceiro "select * from public.carteiras")" "42501|permission denied" "parceiro não lê a tabela carteiras direto"

# =====================================================================================================
# FASE 2 — SQL 2
# =====================================================================================================
echo "== FASE 2: RPCs carteira_* =="
psql_ -d sandbox -f "$SQL2" >/dev/null
ok "SQL 2 aplicado"

psql_ -d sandbox <<EOF
insert into auth.users (id, email, raw_app_meta_data) values
  ('$U_ADM','adm@x','{"role":"admin"}'), ('$U_ADM2','adm2@x','{"role":"admin"}'),
  ('$U_PA','pa@x','{"role":"parceiro"}'), ('$U_PB','pb@x','{"role":"parceiro"}'),
  ('$U_PC','pc@x','{"role":"parceiro"}'), ('$U_PD','pd@x','{"role":"parceiro"}'),
  ('$U_PE','pe@x','{"role":"parceiro"}'), ('$U_PM','pm@x','{"role":"parceiro"}'),
  ('$U_PF','pf@x','{"role":"parceiro"}'), ('$U_PG','pg@x','{"role":"parceiro"}'), ('$U_CRW','crw@x','{"role":"crawler"}');
insert into processos (id, processo_codigo, cnj) values
  ('00000000-0000-0000-0000-000000000001','P1','1000001-00.2020.8.26.0053'),
  ('00000000-0000-0000-0000-000000000002','P2','1000002-00.2020.8.26.0053'),
  ('00000000-0000-0000-0000-000000000003','P3','1000003-00.2020.8.26.0053'),
  ('00000000-0000-0000-0000-000000000004','P4','1000004-00.2020.8.26.0053');
insert into incidentes (id, processo_id, processo_codigo, numero_incidente, cnj) values
  ('00000000-0000-0000-0000-00000000a011','00000000-0000-0000-0000-000000000001','P1','I11','0000011-00.2021.8.26.0053'),
  ('00000000-0000-0000-0000-00000000a012','00000000-0000-0000-0000-000000000001','P1','I12',null),
  ('00000000-0000-0000-0000-00000000a021','00000000-0000-0000-0000-000000000002','P2','I21',null),
  ('00000000-0000-0000-0000-00000000a031','00000000-0000-0000-0000-000000000003','P3','I31',null),
  ('00000000-0000-0000-0000-00000000a032','00000000-0000-0000-0000-000000000003','P3','I32',null),
  ('00000000-0000-0000-0000-00000000a033','00000000-0000-0000-0000-000000000003','P3','I33',null),
  ('00000000-0000-0000-0000-00000000a034','00000000-0000-0000-0000-000000000003','P3','I34',null),
  ('00000000-0000-0000-0000-00000000a035','00000000-0000-0000-0000-000000000003','P3','I35',null),
  ('00000000-0000-0000-0000-00000000a041','00000000-0000-0000-0000-000000000004','P4','I41',null),
  ('00000000-0000-0000-0000-00000000a042','00000000-0000-0000-0000-000000000004','P4','I42',null);
EOF
ok "fixture: 2 admins, 6 parceiros, 1 crawler; 4 processos; 10 incidentes (P1: I11,I12 · P2: I21 · P3: I31..I35 · P4: I41,I42)"

I11=00000000-0000-0000-0000-00000000a011; I12=00000000-0000-0000-0000-00000000a012; I21=00000000-0000-0000-0000-00000000a021
I31=00000000-0000-0000-0000-00000000a031; I32=00000000-0000-0000-0000-00000000a032; I33=00000000-0000-0000-0000-00000000a033
I34=00000000-0000-0000-0000-00000000a034; I35=00000000-0000-0000-0000-00000000a035
I41=00000000-0000-0000-0000-00000000a041; I42=00000000-0000-0000-0000-00000000a042
arr() { local IFS=,; echo "array[$(printf "'%s'," "$@" | sed 's/,$//')]::uuid[]"; }

echo "-- privilégios das RPCs"
for f in "carteira_listar(uuid,boolean)" "carteira_criar(text,uuid)" "carteira_renomear(uuid,text)" "carteira_excluir(uuid)" \
         "carteira_adicionar(uuid,uuid[],text)" "carteira_mover_item(uuid,uuid)" "carteira_remover_itens(uuid[])" \
         "carteira_itens_listar(uuid)" "carteira_marcas(uuid[])"; do
  eq "$(val "select has_function_privilege('anon','public.$f','execute')::text || has_function_privilege('authenticated','public.$f','execute')::text")" \
     "falsetrue" "$f: anon sem EXECUTE, authenticated com"
done
for f in "_carteira_guard()" "_carteira_acesso(uuid)" "_carteira_limites(uuid)" "_carteira_lock(uuid)" "_carteira_max_lote()" "_carteira_checa_lote(uuid[])"; do
  eq "$(val "select has_function_privilege('authenticated','public.$f','execute') or has_function_privilege('anon','public.$f','execute')")" \
     "f" "helper interno $f fora do alcance de anon/authenticated"
done

echo "-- isolamento"
CA="$(como $U_PA parceiro "select carteira_criar('Alpha')")"
CB="$(como $U_PB parceiro "select carteira_criar('Beta')")"
ok "PA criou Alpha ($CA); PB criou Beta ($CB)"
como $U_PB parceiro "select * from carteira_adicionar('$CB', $(arr $I21), 'incidente')" >/dev/null
ITEM_B="$(val "select id from carteira_itens where carteira_id = '$CB'")"
eq "$(como $U_PA parceiro "select string_agg(nome, ',') from carteira_listar()")" "Alpha" "PA lista só as próprias"
eq "$(como $U_PA parceiro "select string_agg(nome, ',') from carteira_listar(p_owner_id => '$U_PB')")" "Alpha" "PA com p_owner_id=PB continua vendo só as próprias"
eq "$(como $U_PA parceiro "select string_agg(nome, ',') from carteira_listar(p_todas => true)")" "Alpha" "PA com p_todas continua vendo só as próprias"
contem "$(erro_como $U_PA parceiro "select * from carteira_itens_listar('$CB')")" "42501|forbidden" "PA não lê itens de B"
contem "$(erro_como $U_PA parceiro "select carteira_renomear('$CB','x')")" "42501|forbidden" "PA não renomeia a de B"
contem "$(erro_como $U_PA parceiro "select * from carteira_adicionar('$CB', $(arr $I11), 'incidente')")" "42501|forbidden" "PA não adiciona na de B"
contem "$(erro_como $U_PA parceiro "select carteira_excluir('$CB')")" "42501|forbidden" "PA não exclui a de B"
contem "$(erro_como $U_PA parceiro "select carteira_remover_itens(array['$ITEM_B']::uuid[])")" "42501|forbidden" "PA não remove item de B"
contem "$(erro_como $U_PA parceiro "select carteira_mover_item('$ITEM_B','$CA')")" "42501|forbidden" "PA não move item de B para a própria"
como $U_PA parceiro "select * from carteira_adicionar('$CA', $(arr $I42), 'incidente')" >/dev/null
ITEM_A="$(val "select id from carteira_itens where carteira_id = '$CA' and incidente_id = '$I42'")"
contem "$(erro_como $U_PA parceiro "select carteira_remover_itens(array['$ITEM_A','$ITEM_B']::uuid[])")" "42501|forbidden" "lote misto (próprio + alheio) no remover → 42501"
eq "$(val "select count(*) from carteira_itens where id in ('$ITEM_A','$ITEM_B')")" "2" "… e nada do lote foi apagado (nem o próprio)"
eq "$(como $U_PA parceiro "select carteira_remover_itens(array['$ITEM_A', gen_random_uuid()]::uuid[])")" "1" "remover só os próprios (id inexistente ignorado)"
contem "$(erro_como $U_PA parceiro "select * from carteira_itens_listar(gen_random_uuid())")" "42501|forbidden" "carteira inexistente = forbidden (não enumera ids)"
eq "$(val "select count(*) from carteira_itens where carteira_id = '$CB'")" "1" "… e a de B segue intacta"

eq "$(como $U_ADM admin "select string_agg(nome, ',') from carteira_listar(p_owner_id => '$U_PB')")" "Beta" "admin lista as de B por p_owner_id"
eq "$(como $U_ADM admin "select count(*) from carteira_listar(p_todas => true)")" "2" "admin lista todas com p_todas"
eq "$(como $U_ADM admin "select count(*) from carteira_listar()")" "0" "admin sem parâmetro lista só as próprias (nenhuma)"
eq "$(como $U_ADM admin "select count(*) from carteira_itens_listar('$CB')")" "1" "admin lê itens de B"
como $U_ADM admin "select carteira_renomear('$CB','Beta Adm')" >/dev/null
eq "$(val "select nome from carteiras where id = '$CB'")" "Beta Adm" "admin renomeia a de B"
eq "$(como $U_ADM admin "select inseridos from carteira_adicionar('$CB', $(arr $I11), 'incidente')")" "1" "admin adiciona na de B"

contem "$(erro_como $U_CRW crawler "select * from carteira_listar()")" "42501|forbidden" "crawler barrado"
contem "$(run authenticated '{"role":"authenticated"}' "select t.err('select * from carteira_listar()')")" "42501|forbidden" "logado sem papel barrado"
contem "$(run authenticated "$FORJ_ADM" "select t.err('select * from carteira_listar(p_todas => true)')")" "42501|forbidden" \
   "user_metadata.role=admin forjado não lista todas"
contem "$(run authenticated "$FORJ_PAR" "select t.err(\$q\$select carteira_criar('x')\$q\$)")" "42501|forbidden" \
   "user_metadata.role=parceiro forjado não cria carteira"
contem "$(run anon "$ANON_C" "select t.err('select * from carteira_listar()')")" "42501|permission denied" "anon sem EXECUTE (barrado antes do guard)"
contem "$(run service_role "$SR_C" "select t.err(\$q\$select carteira_criar('X')\$q\$)")" "22023|owner_obrigatorio" "service_role sem p_owner_id não cria carteira sem dono"
contem "$(erro_como $U_ADM admin "select carteira_criar('X', gen_random_uuid())")" "22023|owner_invalido" "admin criando para usuário inexistente → owner_invalido"

echo "-- itens"
eq "$(como $U_PA parceiro "select inseridos||'/'||ja_existiam from carteira_adicionar('$CA', $(arr $I11), 'incidente')")" "1/0" "adiciona incidente"
eq "$(como $U_PA parceiro "select inseridos||'/'||ja_existiam from carteira_adicionar('$CA', $(arr $I11), 'incidente')")" "0/1" "repetir é idempotente (ja_existiam)"
eq "$(como $U_PA parceiro "select inseridos||'/'||ja_existiam from carteira_adicionar('$CA', $(arr $I11 $I12), 'processo')")" "1/0" "processo: 2 incidentes do mesmo processo viram 1 item"
eq "$(como $U_PA parceiro "select inseridos||'/'||ja_existiam from carteira_adicionar('$CA', $(arr $I12), 'processo')")" "0/1" "processo repetido é idempotente"
eq "$(como $U_PA parceiro "select inseridos||'/'||ja_existiam from carteira_adicionar('$CA', array[gen_random_uuid()], 'incidente')")" "0/0" "id inexistente é ignorado"
contem "$(erro_como $U_PA parceiro "select * from carteira_adicionar('$CA', $(arr $I11), 'xpto')")" "22023|tipo_invalido" "tipo inválido"
CA2="$(como $U_PA parceiro "select carteira_criar('Gamma')")"
eq "$(como $U_PA parceiro "select inseridos from carteira_adicionar('$CA2', $(arr $I11), 'incidente')")" "1" "o mesmo item em duas carteiras"
eq "$(como $U_PA parceiro "select qtd_itens||'/'||qtd_incidentes from carteira_listar() where nome = 'Alpha'")" "2/2" "Alpha: 2 itens, 2 incidentes distintos (I11 avulso ∪ I11,I12 via P1)"
eq "$(como $U_PA parceiro "select string_agg(tipo||':'||coalesce(incidente_cnj,'-')||':'||processo_cnj, ',' order by tipo) from carteira_itens_listar('$CA')")" \
   "incidente:0000011-00.2021.8.26.0053:1000001-00.2020.8.26.0053,processo:-:1000001-00.2020.8.26.0053" "itens_listar traz tipo e CNJs"

echo "-- nome"
contem "$(erro_como $U_PA parceiro "select carteira_criar('  ALPHA ')")" "P0001|nome_duplicado" "nome duplicado (caixa/espaços) no mesmo dono"
contem "$(erro_como $U_PA parceiro "select carteira_criar('   ')")" "22023|nome_invalido" "nome vazio"
contem "$(erro_como $U_PA parceiro "select carteira_criar(repeat('x', 81))")" "22023|nome_invalido" "nome com 81 caracteres"
eq "$(erro_como $U_PB parceiro "select carteira_criar('Alpha')")" "OK" "o mesmo nome em donos diferentes é permitido"
contem "$(erro_como $U_PA parceiro "select carteira_renomear('$CA2','alpha')")" "P0001|nome_duplicado" "renomear para nome existente"

echo "-- mover"
IT_INC="$(val "select id from carteira_itens where carteira_id = '$CA' and tipo = 'incidente'")"
IT_PROC="$(val "select id from carteira_itens where carteira_id = '$CA' and tipo = 'processo'")"
eq "$(como $U_PA parceiro "select carteira_mover_item('$IT_INC','$CA')")" "mesma_carteira" "mover para a mesma carteira é no-op"
eq "$(como $U_PA parceiro "select carteira_mover_item('$IT_INC','$CA2')")" "ja_existia_no_destino" "destino já tem o item → só apaga a origem"
eq "$(val "select count(*) from carteira_itens where id = '$IT_INC'")/$(val "select count(*) from carteira_itens where carteira_id = '$CA2' and incidente_id = '$I11'")" "0/1" "… origem apagada, destino sem duplicata"
eq "$(como $U_PA parceiro "select carteira_mover_item('$IT_PROC','$CA2')")" "movido" "mover item de processo"
eq "$(val "select carteira_id||':'||tipo||':'||processo_id from carteira_itens where id = '$IT_PROC'")" "$CA2:processo:00000000-0000-0000-0000-000000000001" "… sem conversão (continua processo P1)"
contem "$(erro_como $U_PA parceiro "select carteira_mover_item('$IT_PROC','$CB')")" "42501|forbidden" "parceiro não move para carteira alheia"
como $U_PA parceiro "select carteira_excluir('$CA2')" >/dev/null
eq "$(val "select count(*) from carteira_itens where carteira_id = '$CA2'")" "0" "excluir carteira leva os itens em cascata"
PX1="$(como $U_PA parceiro "select carteira_criar('Px1')")"
PX2="$(como $U_PA parceiro "select carteira_criar('Px2')")"
como $U_PA parceiro "select * from carteira_adicionar('$PX1', $(arr $I11), 'processo')" >/dev/null
como $U_PA parceiro "select * from carteira_adicionar('$PX2', $(arr $I12), 'processo')" >/dev/null
IT_PX="$(val "select id from carteira_itens where carteira_id = '$PX1'")"
eq "$(como $U_PA parceiro "select carteira_mover_item('$IT_PX','$PX2')")" "ja_existia_no_destino" "mover item de PROCESSO que já está no destino → dedup (NULL-safe)"
eq "$(val "select count(*) from carteira_itens where carteira_id = '$PX2' and processo_id = '00000000-0000-0000-0000-000000000001'")/$(val "select count(*) from carteira_itens where id = '$IT_PX'")" "1/0" "… 1 no destino, origem apagada"

echo "-- limites"
C1="$(como $U_PC parceiro "select carteira_criar('C1')")"
C2="$(como $U_PC parceiro "select carteira_criar('C2')")"
como $U_PC parceiro "select carteira_criar('C3')" >/dev/null
eq "$(como $U_PC parceiro "select inseridos from carteira_adicionar('$C1', $(arr $I31 $I32 $I33 $I34 $I35), 'incidente')")" "5" "sem linha em usuarios_limites = sem limite"
val "insert into usuarios_limites (user_id, max_carteiras, max_itens) values ('$U_PC', null, null)" >/dev/null
eq "$(erro_como $U_PC parceiro "select carteira_criar('C4')")" "OK" "linha com NULL = sem limite"
val "update usuarios_limites set max_carteiras = 4 where user_id = '$U_PC'" >/dev/null
contem "$(erro_como $U_PC parceiro "select carteira_criar('C5')")" "P0001|limite_carteiras|4|" "max_carteiras estourado, detail = max"
val "update usuarios_limites set max_itens = 8 where user_id = '$U_PC'" >/dev/null
contem "$(erro_como $U_PC parceiro "select * from carteira_adicionar('$C2', $(arr $I11 $I12 $I21 $I41 $I42), 'incidente')")" \
   "P0001|limite_itens|3|8" "lote de 5 novos com cabem 3 → rejeitado (detail=3, hint=8)"
eq "$(val "select count(*) from carteira_itens ci join carteiras c on c.id = ci.carteira_id where c.owner_id = '$U_PC'")" "5" "… e nada foi inserido"
eq "$(como $U_PC parceiro "select inseridos||'/'||ja_existiam from carteira_adicionar('$C1', $(arr $I31 $I32 $I33 $I34 $I35 $I11 $I12 $I21), 'incidente')")" \
   "3/5" "conta só os novos: 3 novos + 5 existentes cabem em 8"
contem "$(erro_como $U_PC parceiro "select * from carteira_adicionar('$C2', $(arr $I41), 'incidente')")" "P0001|limite_itens|0|8" "cheio: cabem 0"
eq "$(como $U_PC parceiro "select inseridos||'/'||ja_existiam from carteira_adicionar('$C1', $(arr $I31), 'incidente')")" "0/1" "cheio, mas só itens já existentes → OK (0 novos)"
contem "$(erro_como $U_ADM admin "select * from carteira_adicionar('$C2', $(arr $I41), 'incidente')")" "P0001|limite_itens|0|8" "admin na carteira do parceiro respeita o limite do parceiro"
CADM="$(como $U_ADM admin "select carteira_criar('Adm')")"
como $U_ADM admin "select * from carteira_adicionar('$CADM', $(arr $I41), 'incidente')" >/dev/null
IT_ADM="$(val "select id from carteira_itens where carteira_id = '$CADM'")"
contem "$(erro_como $U_ADM admin "select carteira_mover_item('$IT_ADM','$C2')")" "P0001|limite_itens|0|8" "admin movendo para carteira de parceiro cheio → limite do dono do destino"
eq "$(val "select carteira_id from carteira_itens where id = '$IT_ADM'")" "$CADM" "… item continua na origem"
IT_C1="$(val "select id from carteira_itens where carteira_id = '$C1' and incidente_id = '$I31'")"
eq "$(como $U_ADM admin "select carteira_mover_item('$IT_C1','$C2')")" "movido" "mover dentro do mesmo dono (cheio) não checa limite"
contem "$(erro_como $U_ADM admin "select carteira_criar('Para PC', '$U_PC')")" "P0001|limite_carteiras|4|" "admin criando para o parceiro respeita o max_carteiras do parceiro"
val "insert into usuarios_limites (user_id, max_carteiras, max_itens) values ('$U_ADM', 0, 0), ('$U_ADM2', 0, 0)" >/dev/null
eq "$(erro_como $U_ADM admin "select carteira_criar('Adm 2')")" "OK" "admin-dono ignora max_carteiras=0"
eq "$(como $U_ADM admin "select inseridos from carteira_adicionar('$CADM', $(arr $I11 $I12 $I21), 'incidente')")" "3" "admin-dono ignora max_itens=0"
CADM2="$(run service_role "$SR_C" "select carteira_criar('De outro admin', '$U_ADM2')")"
eq "$(como $U_ADM admin "select inseridos from carteira_adicionar('$CADM2', $(arr $I11), 'incidente')")" "1" "admin agindo na carteira de OUTRO admin: dono admin = sem limite"
contem "$(run service_role "$SR_C" "select t.err(\$q\$select * from carteira_adicionar('$C2', $(arr $I41), 'incidente')\$q\$)")" "P0001|limite_itens|0|8" "service_role também respeita o limite do dono"
val "update usuarios_limites set max_itens = 9 where user_id = '$U_PC'" >/dev/null
eq "$(como $U_ADM admin "select carteira_mover_item('$IT_ADM','$C2')")" "movido" "mover entre donos com exatamente 1 vaga → movido (sem off-by-one)"
IT_ADM2="$(val "select id from carteira_itens where carteira_id = '$CADM' limit 1")"
contem "$(erro_como $U_ADM admin "select carteira_mover_item('$IT_ADM2','$C2')")" "P0001|limite_itens|0|9" "… o próximo estoura (cabem 0)"
F1="$(como $U_PF parceiro "select carteira_criar('F1')")"
val "insert into usuarios_limites (user_id, max_itens) values ('$U_PF', 1)" >/dev/null
eq "$(como $U_PF parceiro "select inseridos||'/'||ja_existiam from carteira_adicionar('$F1', $(arr $I31 $I32 $I33 $I34 $I35), 'processo')")" "1/0" \
   "limite com p_tipo=processo: 5 incidentes de P3 = 1 item"
contem "$(erro_como $U_PF parceiro "select * from carteira_adicionar('$F1', $(arr $I11 $I41), 'processo')")" "P0001|limite_itens|0|1" "processo: cheio → cabem 0"
val "update usuarios_limites set max_itens = 2 where user_id = '$U_PF'" >/dev/null
contem "$(erro_como $U_PF parceiro "select * from carteira_adicionar('$F1', $(arr $I11 $I41), 'processo')")" "P0001|limite_itens|1|2" "processo: 2 processos novos com cabe 1 → rejeitado (detail=1)"

echo "-- concorrência (duas sessões psql em paralelo no mesmo dono, max_itens=4, 3 itens cada)"
corrida() {  # corrida <uid> <carteira> → imprime o total final de itens do dono
  local uid="$1" cart="$2" cl; cl="$(claims "$uid" parceiro)"
  psql_ -d sandbox -At -c "begin" -c "set local role authenticated" -c "set local request.jwt.claims = '$cl'" \
    -c "select t.err(\$q\$select * from carteira_adicionar('$cart', $(arr $I31 $I32 $I33), 'incidente')\$q\$)" \
    -c "select pg_sleep(2)" -c "commit" > "$TMP/s1.out" 2>&1 &
  local p1=$!
  sleep 0.5
  psql_ -d sandbox -At -c "begin" -c "set local role authenticated" -c "set local request.jwt.claims = '$cl'" \
    -c "select t.err(\$q\$select * from carteira_adicionar('$cart', $(arr $I34 $I35 $I41), 'incidente')\$q\$)" \
    -c "commit" > "$TMP/s2.out" 2>&1 &
  local p2=$!
  wait $p1 $p2
  val "select count(*) from carteira_itens ci join carteiras c on c.id = ci.carteira_id where c.owner_id = '$uid'"
}
D1="$(como $U_PD parceiro "select carteira_criar('D1')")"
val "insert into usuarios_limites (user_id, max_itens) values ('$U_PD', 4), ('$U_PE', 4)" >/dev/null
total="$(corrida $U_PD "$D1")"
echo "   sessão 1: $(tr '\n' ' ' < "$TMP/s1.out")| sessão 2: $(tr '\n' ' ' < "$TMP/s2.out")"
eq "$total" "3" "com o lock: total final ≤ limite (a 2ª sessão esperou e foi rejeitada)"
contem "$(cat "$TMP/s2.out")" "limite_itens|1|4" "… sessão 2 recebeu limite_itens (cabem 1)"

# Controle negativo: sem o lock, a MESMA corrida estoura o limite (prova que o teste discrimina)
val "create or replace function public._carteira_lock(p_owner uuid) returns void language sql volatile security definer set search_path = public as \$\$ select null::void \$\$" >/dev/null
E1="$(como $U_PE parceiro "select carteira_criar('E1')")"
total="$(corrida $U_PE "$E1")"
eq "$total" "6" "controle negativo SEM o lock: a corrida estoura o limite (6 > 4)"
psql_ -d sandbox -f "$SQL2" >/dev/null
ok "SQL 2 reaplicado (lock restaurado; create or replace é reaplicável)"

echo "-- marcas"
M1="$(como $U_PM parceiro "select carteira_criar('M1')")"
M2="$(como $U_PM parceiro "select carteira_criar('M2')")"
como $U_PM parceiro "select * from carteira_adicionar('$M1', $(arr $I21), 'incidente')" >/dev/null
como $U_PM parceiro "select * from carteira_adicionar('$M1', $(arr $I11), 'processo')" >/dev/null
como $U_PM parceiro "select * from carteira_adicionar('$M2', $(arr $I21), 'incidente')" >/dev/null
eq "$(como $U_PM parceiro "select string_agg(right(incidente_id::text,3)||'>'||nome||':'||tipo, ',' order by incidente_id, nome) from carteira_marcas($(arr $I11 $I12 $I21 $I31))")" \
   "011>M1:processo,012>M1:processo,021>M1:incidente,021>M2:incidente" "marcas: via processo (I11, I12), avulso (I21 em 2 carteiras); I31 sem marca"
eq "$(como $U_ADM admin "select string_agg(nome, ',' order by nome) from carteira_marcas($(arr $I21 $I31))")" "Adm" "marcas do admin: só a carteira dele com I21 (as M1/M2 do parceiro não aparecem)"
eq "$(como $U_PB parceiro "select string_agg(nome, ',') from carteira_marcas($(arr $I11 $I21))")" "Beta Adm,Beta Adm" "marcas de PB: só as carteiras dele"
eq "$(run service_role "$SR_C" "select count(*) from carteira_marcas($(arr $I21))")" "0" "service_role (sem usuário) não tem marcas"

echo "-- teto de 500 ids por chamada (lote_grande)"
val "insert into processos (id, processo_codigo) values ('00000000-0000-0000-0000-000000000005','P5');
     insert into incidentes (processo_id, processo_codigo, numero_incidente)
     select '00000000-0000-0000-0000-000000000005','P5','L'||g from generate_series(1,501) g" >/dev/null
L501="(select array_agg(id order by numero_incidente) from incidentes where processo_codigo = 'P5')"
L500="(select array_agg(id) from (select id from incidentes where processo_codigo = 'P5' order by numero_incidente limit 500) x)"
G1="$(como $U_PG parceiro "select carteira_criar('G1')")"
contem "$(erro_como $U_PG parceiro "select * from carteira_adicionar('$G1', $L501, 'incidente')")" "22023|lote_grande|500|" "adicionar com 501 ids → lote_grande"
eq "$(val "select count(*) from carteira_itens where carteira_id = '$G1'")" "0" "… nada inserido"
eq "$(como $U_PG parceiro "select inseridos||'/'||ja_existiam from carteira_adicionar('$G1', $L500, 'incidente')")" "500/0" "adicionar com 500 ids passa"
contem "$(erro_como $U_PG parceiro "select count(*) from carteira_marcas($L501)")" "22023|lote_grande|500|" "marcas com 501 ids → lote_grande"
eq "$(como $U_PG parceiro "select count(*) from carteira_marcas($L500)")" "500" "marcas com 500 ids passa"
# ids dos itens lidos como postgres (authenticated não lê a tabela) e passados como literal
I500="'$(val "select array_agg(id)::text from carteira_itens where carteira_id = '$G1'")'::uuid[]"
contem "$(erro_como $U_PG parceiro "select carteira_remover_itens($I500 || gen_random_uuid())")" "22023|lote_grande|500|" "remover com 501 ids → lote_grande"
eq "$(val "select count(*) from carteira_itens where carteira_id = '$G1'")" "500" "… nada removido"
eq "$(como $U_PG parceiro "select carteira_remover_itens($I500)")" "500" "remover com 500 ids passa"
eq "$(erro_como $U_PG parceiro "select * from carteira_adicionar('$G1', null, 'incidente')")/$(erro_como $U_PG parceiro "select carteira_remover_itens('{}')")" "OK/OK" "NULL/vazio seguem sem erro"

echo "-- FKs em cascata (muda a fixture: fica no fim)"
antes="$(como $U_PM parceiro "select qtd_itens from carteira_listar() where nome = 'M1'")"
val "delete from incidentes where id = '$I21'" >/dev/null
eq "$(val "select count(*) from carteira_itens where incidente_id = '$I21'")" "0" "apagar incidente leva os itens avulsos dele"
eq "$(como $U_PM parceiro "select qtd_itens from carteira_listar() where nome = 'M1'")" "$((antes - 1))" "… e qtd_itens da carteira cai"
val "delete from incidentes where processo_id = '00000000-0000-0000-0000-000000000001'; delete from processos where id = '00000000-0000-0000-0000-000000000001'" >/dev/null
eq "$(val "select count(*) from carteira_itens where processo_id = '00000000-0000-0000-0000-000000000001'")" "0" "apagar processo leva os itens de processo"
val "insert into usuarios_limites (user_id, max_itens) values ('$U_PM', 10)" >/dev/null
val "delete from auth.users where id = '$U_PM'" >/dev/null
eq "$(val "select count(*) from carteiras where owner_id = '$U_PM'")/$(val "select count(*) from usuarios_limites where user_id = '$U_PM'")" "0/0" "apagar usuário leva carteiras e limites"

echo
echo "FOR-222 / FOR-220 SQL 1+2 sandbox: TODOS OS CENÁRIOS OK"
