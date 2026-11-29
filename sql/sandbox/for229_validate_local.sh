#!/usr/bin/env bash
#
# FOR-229 (FOR-220 · Módulo Carteira) — valida num Postgres local descartável:
#   sql/2026-11-29_for229_1_carteira_data.sql
#   sql/2026-11-29_for229_2_fecha_leitura_nao_admin.sql
#   sql/2026-11-29_for229_2b_fecha_mv_resumo_descobertas.sql
#   sql/2026-11-29_for229_teste_pos_aplicacao.sql
#   sql/2026-11-28_for221_2_teste_pos_aplicacao.sql (varre a RPC nova pela classificação)
#
# Ordem de produção: FOR-221 (arquivo real, modo sandbox) → FOR-222 SQL 1 e 2 (arquivos reais; md5 do corpo de
# carteira_marcas/carteira_mover_item conferido contra produção) → MVs/tabelas/sequências com a ACL de produção
# de 2026-11-29 → arquivos desta issue.
#
# NÃO toca produção. Requer PostgreSQL 15+. Uso: sql/sandbox/for229_validate_local.sh
set -euo pipefail

PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@15/bin}"
PORT="${PORT_SANDBOX:-54365}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SQL221_1="$ROOT/sql/2026-11-28_for221_1_revoke_e_guards.sql"
SQL221_2="$ROOT/sql/2026-11-28_for221_2_teste_pos_aplicacao.sql"
SQL222_1="$ROOT/sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql"
SQL222_2="$ROOT/sql/2026-11-28_for220_2_carteiras_rpcs.sql"
SQL1="$ROOT/sql/2026-11-29_for229_1_carteira_data.sql"
SQL2="$ROOT/sql/2026-11-29_for229_2_fecha_leitura_nao_admin.sql"
SQL2B="$ROOT/sql/2026-11-29_for229_2b_fecha_mv_resumo_descobertas.sql"
TESTE="$ROOT/sql/2026-11-29_for229_teste_pos_aplicacao.sql"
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

U_ADMIN=00000000-0000-0000-0000-0000000000a1
U_B=00000000-0000-0000-0000-0000000000b1
U_C=00000000-0000-0000-0000-0000000000c1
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
# como <claims> <sql> → saída da consulta como authenticated com esses claims
como() { psql_ -d sandbox -At -c "begin" -c "set local role authenticated" -c "set local request.jwt.claims = '$1'" -c "$2" -c "commit"; }

"$PGBIN/initdb" -D "$TMP/data" --auth=trust -U postgres >/dev/null
"$PGBIN/pg_ctl" -D "$TMP/data" -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" -l "$TMP/pg.log" -w start >/dev/null
psql_ -c "CREATE DATABASE sandbox" postgres

# =====================================================================================================
# Papéis, default privileges e auth.* como no Supabase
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

CREATE SCHEMA auth;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
CREATE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS
  $$ SELECT coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
  $$ SELECT nullif(auth.jwt() ->> 'sub', '')::uuid $$;
CREATE TABLE auth.users (id uuid PRIMARY KEY, email text, raw_app_meta_data jsonb DEFAULT '{}');
INSERT INTO auth.users (id, email, raw_app_meta_data) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'admin@x',   '{"role":"admin"}'),
  ('00000000-0000-0000-0000-0000000000b1', 'b@x',       '{"role":"parceiro"}'),
  ('00000000-0000-0000-0000-0000000000c1', 'c@x',       '{"role":"parceiro"}'),
  ('00000000-0000-0000-0000-0000000000e1', 'crawler@x', '{"role":"crawler"}');

CREATE SCHEMA sb;   -- utilitários de teste (fora de public)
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
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_codigo text NOT NULL, cnj text, flag_sp boolean DEFAULT true,
  ente_esfera text
);
CREATE TABLE public.incidentes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), processo_id uuid NOT NULL REFERENCES public.processos(id),
  processo_codigo text NOT NULL, numero_incidente text, cnj text, tipo_previsto text, fase text,
  created_at timestamptz DEFAULT now()
);
EOF
ok "schema mínimo (papéis, default privileges e auth.* como no Supabase)"

PGOPTIONS='-c for221.sandbox=on' psql_ -d sandbox -f "$SQL221_1" >/dev/null 2>&1 || falha "FOR-221 (arquivo 1) falhou no sandbox"
psql_ -d sandbox -f "$SQL222_1" >/dev/null
psql_ -d sandbox -f "$SQL222_2" >/dev/null
ok "FOR-221 (modo sandbox) e FOR-222 SQL 1 e 2 aplicados (arquivos reais)"
eq "$(val "select string_agg(proname || '=' || md5(prosrc), ',' order by proname) from pg_proc
             where pronamespace = 'public'::regnamespace and proname in ('carteira_marcas', 'carteira_mover_item')")" \
   "carteira_marcas=a356d8b3d55440550a171fe8248533e3,carteira_mover_item=da94d2214586189380c937a2a84c637d" \
   "FOR-222 local = produção: md5(prosrc) das duas funções igual ao vivo de 2026-11-29"
eq "$(val "select string_agg(proacl::text, ' ' order by proname) from pg_proc where proname in ('carteira_marcas', 'carteira_mover_item')")" \
   "{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres} {postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}" \
   "ACL das duas igual à de produção"

# ---- objetos sem RLS com a ACL de produção de 2026-11-29 ------------------------------------------
psql_ -d sandbox <<'EOF'
CREATE MATERIALIZED VIEW public.mv_processos_agrupado AS SELECT p.id, p.processo_codigo FROM public.processos p;
CREATE MATERIALIZED VIEW public.mv_advogado_carteira AS SELECT 'SP1'::text AS oab, 1::bigint AS n;
CREATE MATERIALIZED VIEW public.mv_resumo_descobertas AS
  SELECT 'dia'::text AS periodo, 'total'::text AS dimensao, 'total'::text AS chave, count(*) AS n FROM public.incidentes
  UNION ALL
  SELECT 'semana', 'esfera', coalesce(p.ente_esfera, 'Outro'), count(*)
    FROM public.incidentes i JOIN public.processos p ON p.id = i.processo_id GROUP BY 3;
CREATE MATERIALIZED VIEW public.mv_partes_passivas_mais_comuns AS SELECT 'X'::text AS nome, 1::bigint AS n_processos;
CREATE TABLE public.backfill_numero_depre_estado (id int PRIMARY KEY, cursor uuid);
CREATE TABLE public.backfill_valor_depre_estado (id int PRIMARY KEY, cursor uuid);
INSERT INTO public.backfill_numero_depre_estado VALUES (1, null);
INSERT INTO public.backfill_valor_depre_estado VALUES (1, null);
CREATE TABLE public.djen_advogados (id bigserial PRIMARY KEY, nome text);
CREATE TABLE public.djen_depre (id bigserial PRIMARY KEY, cnj_normalizado text);
CREATE TABLE public.djen_link_diag (id bigserial PRIMARY KEY, obs text);
ALTER TABLE public.djen_advogados ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.djen_depre ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.djen_link_diag ENABLE ROW LEVEL SECURITY;
CREATE POLICY djen_advogados_admin_ou_crawler ON public.djen_advogados FOR ALL TO authenticated
  USING ((SELECT public.is_admin_or_crawler())) WITH CHECK ((SELECT public.is_admin_or_crawler()));
-- tabelas de dados com RLS só admin/crawler (FOR-225), como em produção
ALTER TABLE public.processos ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.incidentes ENABLE ROW LEVEL SECURITY;
CREATE POLICY processos_admin_ou_crawler ON public.processos FOR ALL TO authenticated
  USING ((SELECT public.is_admin_or_crawler())) WITH CHECK ((SELECT public.is_admin_or_crawler()));
CREATE POLICY incidentes_admin_ou_crawler ON public.incidentes FOR ALL TO authenticated
  USING ((SELECT public.is_admin_or_crawler())) WITH CHECK ((SELECT public.is_admin_or_crawler()));
-- view protegida pela RLS da base (como precatorios_publico)
CREATE TABLE public.precatorios (processo_depre text, saldo_depre bigint);
ALTER TABLE public.precatorios ENABLE ROW LEVEL SECURITY;
CREATE VIEW public.precatorios_publico WITH (security_invoker = true) AS SELECT * FROM public.precatorios;
-- ACL de 2026-11-29 nos objetos tratados
REVOKE SELECT ON public.mv_processos_agrupado, public.mv_advogado_carteira, public.mv_resumo_descobertas FROM anon;
REVOKE ALL ON public.backfill_numero_depre_estado, public.backfill_valor_depre_estado FROM anon;
REVOKE ALL ON public.mv_partes_passivas_mais_comuns FROM anon, authenticated;
REVOKE ALL ON public.precatorios_publico FROM anon;
-- leitor security definer (como buscar_processos_agrupado/buscar_advogados): fora de public, só para o teste
CREATE FUNCTION sb.leitor_definer() RETURNS bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS
  $$ SELECT (SELECT count(*) FROM public.mv_processos_agrupado) + (SELECT count(*) FROM public.mv_advogado_carteira)
          + (SELECT count(*) FROM public.backfill_valor_depre_estado) $$;
GRANT USAGE ON SCHEMA sb TO authenticated;
GRANT EXECUTE ON FUNCTION sb.leitor_definer() TO authenticated;
EOF
eq "$(val "select string_agg(c.relname || ':' || has_table_privilege('authenticated', c.oid, 'select')::text, ',' order by c.relname)
             from pg_class c where c.relnamespace = 'public'::regnamespace and c.relname ~ '^(mv_|backfill_)' and c.relkind in ('m','r')")" \
   "backfill_numero_depre_estado:true,backfill_valor_depre_estado:true,mv_advogado_carteira:true,mv_partes_passivas_mais_comuns:false,mv_processos_agrupado:true,mv_resumo_descobertas:true" \
   "ACL de partida (2026-11-29)"
eq "$(val "select has_sequence_privilege('anon', 'public.djen_advogados_id_seq', 'update')::text || has_sequence_privilege('authenticated', 'public.djen_advogados_id_seq', 'update')::text")" \
   "truetrue" "sequências: ACL de partida (2026-11-29)"

# ---- fixture de carteira ------------------------------------------------------------------------------
P1=10000000-0000-0000-0000-000000000001; P2=10000000-0000-0000-0000-000000000002
I1=20000000-0000-0000-0000-000000000011; I2=20000000-0000-0000-0000-000000000012; I3=20000000-0000-0000-0000-000000000021
CX=40000000-0000-0000-0000-0000000000b1; CY=40000000-0000-0000-0000-0000000000b2; CZ=40000000-0000-0000-0000-0000000000b3
CW=40000000-0000-0000-0000-0000000000b4; CC=40000000-0000-0000-0000-0000000000c1
psql_ -d sandbox <<EOF
INSERT INTO processos (id, processo_codigo, ente_esfera) VALUES ('$P1', 'P1', 'estadual'), ('$P2', 'P2', 'municipal');
INSERT INTO incidentes (id, processo_id, processo_codigo, numero_incidente) VALUES
  ('$I1', '$P1', 'I1', 'i1'), ('$I2', '$P1', 'I2', 'i2'), ('$I3', '$P2', 'I3', 'i3');
INSERT INTO carteiras (id, owner_id, nome) VALUES
  ('$CX', '$U_B', 'X processo antes'), ('$CY', '$U_B', 'Y avulso antes'), ('$CZ', '$U_B', 'Z empate'),
  ('$CW', '$U_B', 'W destino'), ('$CC', '$U_C', 'C de outro dono');
-- X: processo P1 em 01/01, avulso I1 em 01/03 → I1 vem do processo (mais antigo)
-- Y: processo P1 em 01/05, avulso I1 em 01/02 → I1 vem do avulso
-- Z: os dois no mesmo instante → tipo 'incidente'
INSERT INTO carteira_itens (carteira_id, tipo, processo_id, incidente_id, created_at) VALUES
  ('$CX', 'processo', '$P1', null, '2026-01-01'), ('$CX', 'incidente', null, '$I1', '2026-03-01'),
  ('$CY', 'processo', '$P1', null, '2026-05-01'), ('$CY', 'incidente', null, '$I1', '2026-02-01'),
  ('$CZ', 'processo', '$P1', null, '2026-04-04'), ('$CZ', 'incidente', null, '$I1', '2026-04-04'),
  ('$CX', 'incidente', null, '$I3', '2026-01-10'),
  ('$CW', 'incidente', null, '$I1', '2026-06-06'),
  ('$CC', 'processo', '$P1', null, '2026-01-01');
REFRESH MATERIALIZED VIEW mv_resumo_descobertas;
EOF
ok "fixture: 2 processos, 3 incidentes, 4 carteiras de B e 1 de C"

# ---- for221_2 baseline ---------------------------------------------------------------------------------
out=$(psql_ -d sandbox -f "$SQL221_2" 2>&1 || true)
grep -q "FOR-221 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "for221_2 (baseline) reportou falhas"; }
ok "for221_2 baseline: 0 falhas"

# marcas ANTES (versão viva): 2 linhas para I1 na mesma carteira X (union all)
eq "$(como "$PB" "select count(*) from public.carteira_marcas(array['$I1']::uuid[]) where carteira_id = '$CX'" | tail -1)" "2" \
   "controle: a versão viva devolve 2 linhas para I1 em X (avulso + processo)"

# =====================================================================================================
echo "== SQL 1: drift =="
# =====================================================================================================
psql_ -d sandbox -c "create table sb.def_mover as select pg_get_functiondef('public.carteira_mover_item(uuid,uuid)'::regprocedure) as def"
psql_ -d sandbox -c "$(val "select replace(def, 'return ''movido'';', 'return ''movido''; -- mudança externa') from sb.def_mover")"
saida="$(psql_ -d sandbox -f "$SQL1" 2>&1 || true)"
contem "$saida" "carteira_mover_item(uuid,uuid) mudou desde 2026-11-29" "SQL 1: drift detectado (mover alterado por fora)"
eq "$(val "select pg_get_function_result('public.carteira_marcas(uuid[])'::regprocedure) like '%adicionado_em%'")|$(val "select to_regclass('for221_backup.for229_funcoes') is null")" \
   "f|t" "… e nada mudou (marcas sem a coluna, sem backup)"
psql_ -d sandbox -c "$(val "select def from sb.def_mover")"
eq "$(val "select md5(prosrc) from pg_proc where proname = 'carteira_mover_item'")" "da94d2214586189380c937a2a84c637d" "mover vivo restaurado"

# =====================================================================================================
echo "== SQL 1: aplicação =="
# =====================================================================================================
saida="$(psql_ -d sandbox -f "$SQL1" 2>&1)" || { echo "$saida"; falha "SQL 1 falhou"; }
contem "$saida" "FOR-229 SQL 1: ok" "SQL 1 aplicado (auto-checagem ok)"
echo "    md5 novos: $(val "select string_agg(proname || '=' || md5(prosrc), ' ' order by proname) from pg_proc where proname in ('carteira_marcas','carteira_mover_item')")"
eq "$(val "select string_agg(proacl::text, ' ' order by proname) from pg_proc where proname in ('carteira_marcas', 'carteira_mover_item')")" \
   "{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres} {postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}" \
   "ACL das duas igual à anterior (sem anon)"
eq "$(val "select string_agg(md5(prosrc), ',' order by assinatura) from for221_backup.for229_funcoes")" \
   "a356d8b3d55440550a171fe8248533e3,da94d2214586189380c937a2a84c637d" "backup com os corpos vivos"
eq "$(val "select has_table_privilege('authenticated', 'for221_backup.for229_funcoes', 'select')")" "f" "backup sem leitura para authenticated"

marcas() { como "$1" "select string_agg(carteira_id::text || ':' || tipo || ':' || to_char(adicionado_em, 'YYYY-MM-DD'), ' ' order by nome) from public.carteira_marcas(array['$2']::uuid[])" | tail -1; }
eq "$(marcas "$PB" "$I1")" "$CW:incidente:2026-06-06 $CX:processo:2026-01-01 $CY:incidente:2026-02-01 $CZ:incidente:2026-04-04" \
   "I1: 1 linha por carteira; data mais antiga (X do processo, Y do avulso); empate em Z → incidente; W só avulso"
eq "$(como "$PB" "select count(*) - count(distinct (incidente_id, carteira_id)) from public.carteira_marcas(array['$I1','$I2','$I3']::uuid[])" | tail -1)" "0" \
   "nenhuma duplicata incidente × carteira em lote"
eq "$(marcas "$PB" "$I2")" "$CX:processo:2026-01-01 $CY:processo:2026-05-01 $CZ:processo:2026-04-04" "I2 (só via processo): data do item processo"
eq "$(como "$PB" "select string_agg(incidente_id::text, ',' order by incidente_id) from (select distinct incidente_id from public.carteira_marcas(array['$I1','$I2','$I3']::uuid[])) x" | tail -1)" "$I1,$I2,$I3" "lote com 3 incidentes"
eq "$(marcas "$PC" "$I1")" "$CC:processo:2026-01-01" "parceiro C só vê a carteira dele"
eq "$(marcas "$ADMIN" "$I1")" "" "admin sem carteira própria: nada (marcas são do usuário logado)"
eq "$(try authenticated "$CRAWLER" "select * from public.carteira_marcas(array[]::uuid[])")|$(try anon "$ANON" "select * from public.carteira_marcas(array[]::uuid[])")|$(try authenticated "$SEMP" "select * from public.carteira_marcas(array[]::uuid[])")" \
   "forbidden|negado|forbidden" "carteira_marcas: crawler e sem papel forbidden, anon negado"
contem "$(try authenticated "$PB" "select * from public.carteira_marcas(array(select gen_random_uuid() from generate_series(1, 501)))")" "lote_grande" "teto de lote mantido"

item() { val "select id from carteira_itens where carteira_id = '$1' and coalesce(incidente_id, processo_id) = '$2'"; }
desde() { val "select to_char(created_at, 'YYYY-MM-DD') from carteira_itens where carteira_id = '$1' and coalesce(incidente_id, processo_id) = '$2'"; }
HOJE=$(val "select to_char(now(), 'YYYY-MM-DD')")
it=$(item "$CX" "$I3")
eq "$(como "$PB" "select public.carteira_mover_item('$it', '$CY')" | tail -1)" "movido" "mover I3 de X para Y"
eq "$(desde "$CY" "$I3")" "$HOJE" "item movido ganha created_at = now() (data de entrada em Y)"
eq "$(marcas "$PB" "$I3")" "$CY:incidente:$HOJE" "marcas de I3 mostram a data nova"
it=$(item "$CX" "$I1")
eq "$(como "$PB" "select public.carteira_mover_item('$it', '$CW')" | tail -1)" "ja_existia_no_destino" "mover I1 de X para W (W já tinha I1)"
eq "$(desde "$CW" "$I1")|$(item "$CX" "$I1")" "2026-06-06|" "já existia: o item do destino mantém a data dele; a origem sai"
it=$(item "$CW" "$I1")
eq "$(como "$PB" "select public.carteira_mover_item('$it', '$CW')" | tail -1)|$(desde "$CW" "$I1")" "mesma_carteira|2026-06-06" "mesma carteira: nada muda"
it=$(item "$CY" "$I3")
eq "$(try authenticated "$PC" "select public.carteira_mover_item('$it', '$CC')")" "forbidden" "parceiro alheio não move"

# ---- created_at null (a coluna aceita null) ------------------------------------------------------------
CN1=40000000-0000-0000-0000-0000000000b5; CN2=40000000-0000-0000-0000-0000000000b6
psql_ -d sandbox <<EOS
INSERT INTO carteiras (id, owner_id, nome) VALUES ('$CN1', '$U_B', 'N1 avulso null'), ('$CN2', '$U_B', 'N2 tudo null');
INSERT INTO carteira_itens (carteira_id, tipo, processo_id, incidente_id, created_at) VALUES
  ('$CN1', 'incidente', null, '$I3', null), ('$CN1', 'processo', '$P2', null, '2026-07-07'),
  ('$CN2', 'incidente', null, '$I3', null), ('$CN2', 'processo', '$P2', null, null);
EOS
eq "$(como "$PB" "select string_agg(tipo || ':' || coalesce(to_char(adicionado_em, 'YYYY-MM-DD'), 'null'), ' ' order by nome) from public.carteira_marcas(array['$I3']::uuid[]) where carteira_id in ('$CN1', '$CN2')" | tail -1)" \
   "processo:2026-07-07 incidente:null" "created_at null: data conhecida vence o null; tudo null → tipo incidente e adicionado_em null"
psql_ -d sandbox -c "delete from carteiras where id in ('$CN1', '$CN2')"

# ---- mover item processo ------------------------------------------------------------------------------
CP=40000000-0000-0000-0000-0000000000b7
psql_ -d sandbox -c "insert into carteiras (id, owner_id, nome) values ('$CP', '$U_B', 'P destino processo'); insert into carteira_itens (carteira_id, tipo, incidente_id, created_at) values ('$CP', 'incidente', '$I1', '2025-12-12')"
it=$(item "$CX" "$P1")
eq "$(como "$PB" "select public.carteira_mover_item('$it', '$CP')" | tail -1)" "movido" "mover item processo P1 de X para P (que já tem avulso I1 mais antigo)"
eq "$(como "$PB" "select string_agg(tipo || ':' || to_char(adicionado_em, 'YYYY-MM-DD'), ' ' order by incidente_id) from public.carteira_marcas(array['$I1','$I2']::uuid[]) where carteira_id = '$CP'" | tail -1)" \
   "incidente:2025-12-12 processo:$HOJE" "I1 fica com o avulso antigo; I2 (só via processo) com a data de hoje"
it=$(item "$CP" "$P1")
eq "$(como "$PB" "select public.carteira_mover_item('$it', '$CY')" | tail -1)|$(desde "$CY" "$P1")" "ja_existia_no_destino|2026-05-01" "processo já no destino: mantém a data do destino"

# ---- admin move entre donos (lock duplo + limite do dono do destino) ---------------------------------
it=$(item "$CP" "$I1")
psql_ -d sandbox -c "insert into usuarios_limites (user_id, max_itens) values ('$U_C', 1)"
contem "$(try authenticated "$ADMIN" "select public.carteira_mover_item('$it', '$CC')")" "limite_itens" "admin → carteira de C no limite: limite_itens"
eq "$(desde "$CP" "$I1")" "2025-12-12" "… e o item não muda de carteira nem de data"
psql_ -d sandbox -c "update usuarios_limites set max_itens = 10 where user_id = '$U_C'"
eq "$(como "$ADMIN" "select public.carteira_mover_item('$it', '$CC')" | tail -1)|$(desde "$CC" "$I1")" "movido|$HOJE" "admin move de B para C: created_at = hoje"
eq "$(marcas "$PC" "$I1")|$(como "$PB" "select count(*) from public.carteira_marcas(array['$I1']::uuid[]) where carteira_id = '$CC'" | tail -1)" \
   "$CC:processo:2026-01-01|0" "marcas: C vê a carteira dele (processo mais antigo que o avulso movido); B não vê a de C"
psql_ -d sandbox -c "delete from usuarios_limites where user_id = '$U_C'"

# ---- idempotência -----------------------------------------------------------------------------------
saida="$(psql_ -d sandbox -f "$SQL1" 2>&1)" || { echo "$saida"; falha "reaplicar SQL 1 falhou"; }
eq "$(val "select string_agg(md5(prosrc), ',' order by assinatura) from for221_backup.for229_funcoes")" \
   "a356d8b3d55440550a171fe8248533e3,da94d2214586189380c937a2a84c637d" "SQL 1 reaplicado: ok, backup intacto"

# =====================================================================================================
echo "== SQL 2 e 2b =="
# =====================================================================================================
saida="$(psql_ -d sandbox -f "$SQL2B" 2>&1 || true)"
contem "$saida" "SQL 2 não aplicado" "2b antes do 2 aborta com mensagem clara"
eq "$(val "select has_table_privilege('authenticated', 'public.mv_resumo_descobertas', 'select')")" "t" "… e não revoga nada"

acl_snapshot() { echo "create table $1 as select c.relname, a.grantee::regrole::text as grantee, a.privilege_type from pg_class c cross join lateral aclexplode(c.relacl) a where c.relnamespace = 'public'::regnamespace and c.relkind in ('m','r','S','v')"; }
# 4ª sequência fora das djen_* (nasce com o default do schema): o SQL 2 trata todas as de public
psql_ -d sandbox -c "create sequence public.outra_seq"
psql_ -d sandbox -c "$(acl_snapshot sb.acl_antes)"
psql_ -d sandbox -c "create table sb.classe_antes as select * from for221_backup.classificacao"

saida="$(psql_ -d sandbox -f "$SQL2" 2>&1)" || { echo "$saida"; falha "SQL 2 falhou"; }
contem "$saida" "FOR-229 SQL 2: ok" "SQL 2 aplicado (auto-checagem ok)"

for obj in mv_processos_agrupado mv_advogado_carteira backfill_numero_depre_estado backfill_valor_depre_estado mv_partes_passivas_mais_comuns; do
  eq "$(try authenticated "$PB" "select 1 from public.$obj limit 0")|$(try authenticated "$SEMP" "select 1 from public.$obj limit 0")|$(try authenticated "$ADMIN" "select 1 from public.$obj limit 0")|$(try anon "$ANON" "select 1 from public.$obj limit 0")|$(try service_role "$SERVICE" "select 1 from public.$obj limit 0")" \
     "negado|negado|negado|negado|ok" "$obj: parceiro, sem papel, admin e anon sem leitura direta; service_role lê"
done
eq "$(try authenticated "$PB" "select 1 from public.mv_resumo_descobertas limit 0")|$(try anon "$ANON" "select 1 from public.mv_resumo_descobertas limit 0")" "ok|negado" \
   "mv_resumo_descobertas antes do 2b: authenticated ainda lê (frontend atual), anon não"
eq "$(try authenticated "$ADMIN" "insert into public.backfill_valor_depre_estado values (2, null)")" "negado" "estado do backfill: sem escrita para authenticated"
eq "$(como "$PB" "select sb.leitor_definer()" | tail -1)" "$(val "select sb.leitor_definer()")" "leitor security definer (como as RPCs de advogados/agrupado) segue lendo"
psql_ -d sandbox -c "refresh materialized view public.mv_processos_agrupado; refresh materialized view public.mv_resumo_descobertas"
ok "refresh das MVs como postgres (cron) segue funcionando"

N_MV=$(val "select count(*) from public.mv_resumo_descobertas")
eq "$(como "$ADMIN" "select count(*) from public.resumo_descobertas_mv()" | tail -1)" "$N_MV" "admin: resumo_descobertas_mv() devolve as $N_MV linhas da MV"
eq "$(como "$ADMIN" "select string_agg(periodo||dimensao||chave||n, ',' order by 1) from public.resumo_descobertas_mv()" | tail -1)" \
   "$(val "select string_agg(periodo||dimensao||chave||n, ',' order by 1) from public.mv_resumo_descobertas")" "… com o mesmo conteúdo"
eq "$(try service_role "$SERVICE" "select * from public.resumo_descobertas_mv()")|$(try authenticated "$PB" "select * from public.resumo_descobertas_mv()")|$(try authenticated "$SEMP" "select * from public.resumo_descobertas_mv()")|$(try authenticated "$CRAWLER" "select * from public.resumo_descobertas_mv()")|$(try anon "$ANON" "select * from public.resumo_descobertas_mv()")" \
   "ok|forbidden|forbidden|forbidden|negado" "RPC nova: service_role ok; parceiro, sem papel e crawler forbidden; anon negado"

eq "$(try authenticated "$CRAWLER" "insert into public.djen_advogados (nome) values ('x')")" "ok" "sequência: insert do worker com login crawler (nextval) segue funcionando"
eq "$(try authenticated "$CRAWLER" "select setval('public.djen_advogados_id_seq', 1)")|$(try anon "$ANON" "select nextval('public.djen_advogados_id_seq')")" \
   "negado|negado" "sequência: setval negado para authenticated, nextval negado para anon"

# idempotência
saida="$(psql_ -d sandbox -f "$SQL2" 2>&1)" || { echo "$saida"; falha "reaplicar SQL 2 falhou"; }
eq "$(val "select count(*) from for221_backup.classificacao where nome = 'resumo_descobertas_mv'")|$(val "select count(*) from for221_backup.for229_acl")" "1|9" "SQL 2 reaplicado: 1 linha de classificação, backup de ACL dos 9 objetos (5 + 4 sequências)"

# teste pós-aplicação (2b pendente)
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
grep -q "FOR-229 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "teste pós-aplicação (antes do 2b) reportou falhas"; }
grep -q "SQL 2b pendente" <<<"$out" || { echo "$out"; falha "teste pós-aplicação deveria avisar que o 2b está pendente"; }
ok "teste pós-aplicação antes do 2b: 0 falhas, 2b pendente avisado"
out=$(psql_ -d sandbox -f "$SQL221_2" 2>&1 || true)
grep -q "FOR-221 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "for221_2 depois do SQL 2 reportou falhas"; }
ok "for221_2 depois do SQL 2: 0 falhas (varredura inclui resumo_descobertas_mv)"

eq "$(val "select has_sequence_privilege('anon', 'public.outra_seq', 'usage')::text || has_sequence_privilege('authenticated', 'public.outra_seq', 'update')::text")" "falsefalse" "sequência fora das djen_* também tratada"

# controle negativo: leitor security invoker de objeto fechado
psql_ -d sandbox -c "create function public.f_for229_controle() returns bigint language sql stable as 'select count(*) from public.mv_processos_agrupado'; grant execute on function public.f_for229_controle() to authenticated"
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
grep -q "f_for229_controle() é security invoker" <<<"$out" || { echo "$out"; falha "teste não pegou leitor security invoker"; }
ok "controle negativo: o teste acusa função security invoker que lê objeto fechado"
psql_ -d sandbox -c "drop function public.f_for229_controle()"

# controle negativo da varredura do teste: view sem security_invoker e tabela sem RLS legíveis
psql_ -d sandbox -c "create view public.v_for229_controle as select 1 as x; create table public.t_for229_controle (x int)"
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
grep -q "v_for229_controle (relkind v) sem RLS" <<<"$out" && grep -q "t_for229_controle (relkind r) sem RLS" <<<"$out" \
  || { echo "$out"; falha "varredura do teste não pegou view/tabela legíveis"; }
ok "controle negativo: o teste acusa view sem security_invoker e tabela sem RLS legíveis"
psql_ -d sandbox -c "drop view public.v_for229_controle; drop table public.t_for229_controle"

saida="$(psql_ -d sandbox -f "$SQL2B" 2>&1)" || { echo "$saida"; falha "SQL 2b falhou"; }
contem "$saida" "FOR-229 SQL 2b: ok" "SQL 2b aplicado"
eq "$(try authenticated "$ADMIN" "select 1 from public.mv_resumo_descobertas limit 0")|$(try authenticated "$PB" "select 1 from public.mv_resumo_descobertas limit 0")|$(como "$ADMIN" "select count(*) from public.resumo_descobertas_mv()" | tail -1)" \
   "negado|negado|$N_MV" "depois do 2b: leitura direta negada para todo login; admin segue pela RPC"
psql_ -d sandbox -f "$SQL2B" >/dev/null 2>&1 || falha "reaplicar 2b falhou"
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
echo "$out" | grep -E "FOR-229 TESTE|2b" | sed 's/^/    | /'
grep -q "FOR-229 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "teste pós-aplicação (depois do 2b) reportou falhas"; }
grep -q "SQL 2b aplicado" <<<"$out" || falha "teste deveria reconhecer o 2b aplicado"
ok "teste pós-aplicação depois do 2b: 0 falhas"

# =====================================================================================================
echo "== ROLLBACK (extraído do cabeçalho de cada arquivo) =="
# =====================================================================================================
rollback_de "$SQL2B" | psql_ -d sandbox >/dev/null
rollback_de "$SQL2" | psql_ -d sandbox 2>&1 | grep -E "ERRO|ERROR" && falha "rollback do SQL 2 falhou" || true
psql_ -d sandbox -c "$(acl_snapshot sb.acl_depois)"
eq "$(val "select count(*) from (select * from sb.acl_antes except select * from sb.acl_depois) x")|$(val "select count(*) from (select * from sb.acl_depois except select * from sb.acl_antes) x")" \
   "0|0" "rollback 2b+2: privilégios de todos os objetos de public iguais aos de antes"
eq "$(val "select to_regprocedure('public.resumo_descobertas_mv()') is null")|$(val "select count(*) from (select * from for221_backup.classificacao except select * from sb.classe_antes) x")" \
   "t|0" "rollback 2: RPC removida e classificação igual à anterior"
n_itens=$(val "select count(*) from carteira_itens")
rollback_de "$SQL1" | psql_ -d sandbox 2>&1 | grep -E "ERRO|ERROR" && falha "rollback do SQL 1 falhou" || true
eq "$(val "select string_agg(proname || '=' || md5(prosrc) || ':' || proacl::text, ' ' order by proname) from pg_proc where proname in ('carteira_marcas','carteira_mover_item')")" \
   "carteira_marcas=a356d8b3d55440550a171fe8248533e3:{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres} carteira_mover_item=da94d2214586189380c937a2a84c637d:{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}" \
   "rollback 1: corpos vivos e ACL de volta"
eq "$(val "select pg_get_function_result('public.carteira_marcas(uuid[])'::regprocedure)")" "TABLE(incidente_id uuid, carteira_id uuid, nome text, tipo text)" "rollback 1: retorno de 4 colunas"
eq "$(val "select count(*) from carteira_itens")" "$n_itens" "rollback não mexe em dados de carteira"
out=$(psql_ -d sandbox -f "$SQL221_2" 2>&1 || true)
grep -q "FOR-221 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "for221_2 depois do rollback reportou falhas"; }
ok "for221_2 depois do rollback: 0 falhas"

# ---- reaplicar tudo -----------------------------------------------------------------------------------
for f in "$SQL1" "$SQL2" "$SQL2B"; do psql_ -d sandbox -f "$f" >/dev/null 2>&1 || falha "reapply de $(basename "$f") após rollback falhou"; done
out=$(psql_ -d sandbox -f "$TESTE" 2>&1 || true)
grep -q "FOR-229 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "teste pós-aplicação após reapply reportou falhas"; }
out=$(psql_ -d sandbox -f "$SQL221_2" 2>&1 || true)
grep -q "FOR-221 TESTE: 0 falha(s)" <<<"$out" || { echo "$out"; falha "for221_2 após reapply reportou falhas"; }
eq "$(val "select string_agg(md5(prosrc), ',' order by assinatura) from for221_backup.for229_funcoes")" \
   "a356d8b3d55440550a171fe8248533e3,da94d2214586189380c937a2a84c637d" "backup continua com os corpos vivos após rollback + reapply"
ok "reapply após rollback: testes FOR-229 e FOR-221 com 0 falhas"

echo
echo "TODOS OS CENÁRIOS PASSARAM"
