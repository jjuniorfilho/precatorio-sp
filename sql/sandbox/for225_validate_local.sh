#!/usr/bin/env bash
#
# FOR-225 — valida, num Postgres local descartável (nunca toca produção), a troca das policies
# "FOR ALL TO authenticated USING (true)" por is_admin_or_crawler():
#   - sem o helper da FOR-221 o SQL aborta e não muda nada;
#   - admin, crawler e service_role: SELECT/INSERT/UPDATE/DELETE OK nas 13 tabelas;
#   - parceiro e login sem papel: SELECT 0 linhas, INSERT 42501, UPDATE/DELETE 0 linhas;
#   - anon: idem (sem policy);
#   - a função vira InitPlan (1x por statement);
#   - teste pós-aplicação (sql/2026-11-28_for225_teste_pos_aplicacao.sql) → 0 falha(s);
#   - ROLLBACK do cabeçalho devolve o catálogo de policies IDÊNTICO ao de antes; reaplicar é idempotente.
#
# Policies "antes" = cópia do catálogo vivo (pg_policies, 2026-11-28). Helpers = mesma definição da FOR-221
# (sql/2026-11-28_for221_1_revoke_e_guards.sql, PR #60).
#
# Requer PostgreSQL 15+. Uso: sql/sandbox/for225_validate_local.sh
set -euo pipefail

PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@15/bin}"
PORT="${PORT_SANDBOX:-54363}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SQL="$ROOT/sql/2026-11-28_for225_rls_admin_ou_crawler.sql"
TESTE="$ROOT/sql/2026-11-28_for225_teste_pos_aplicacao.sql"
TMP="$(mktemp -d)"
[[ -x "$PGBIN/initdb" ]] || { echo "ERRO: initdb não encontrado em $PGBIN (defina PGBIN)"; exit 2; }

cleanup() { "$PGBIN/pg_ctl" -D "$TMP/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

export PGOPTIONS="-c client_min_messages=warning"  # sem NOTICE de "drop policy if exists"
psql_() { "$PGBIN/psql" -h 127.0.0.1 -p "$PORT" -U postgres -q -v ON_ERROR_STOP=1 "$@"; }
val() { psql_ -d sandbox -At -c "$1"; }
falha() { echo "✘ $*" >&2; exit 1; }
ok() { echo "✔ $*"; }
eq() { [[ "$1" == "$2" ]] && ok "$3 ($1)" || falha "$3: esperado '$2', veio '$1'"; }

TABELAS=(andamentos classificacao_regras coleta_config coleta_runs cumprimentos djen_advogados djen_depre djen_dias
         djen_link_diag eproc_pendentes incidentes partes processos)
ANON='{"role":"anon"}'
ADMIN='{"role":"authenticated","sub":"00000000-0000-0000-0000-00000000000a","app_metadata":{"role":"admin"}}'
CRAWLER='{"role":"authenticated","sub":"00000000-0000-0000-0000-00000000000c","app_metadata":{"role":"crawler"}}'
PARCEIRO='{"role":"authenticated","sub":"00000000-0000-0000-0000-00000000000b","app_metadata":{"role":"parceiro"}}'
SEMPAPEL='{"role":"authenticated","sub":"00000000-0000-0000-0000-00000000000d","app_metadata":{"provider":"email"}}'
SERVICE='{"role":"service_role"}'

"$PGBIN/initdb" -D "$TMP/data" --auth=trust -U postgres >/dev/null
"$PGBIN/pg_ctl" -D "$TMP/data" -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" -l "$TMP/pg.log" -w start >/dev/null
psql_ -c "CREATE DATABASE sandbox" postgres

# ---- Papéis, default privileges e auth.jwt() como no Supabase -------------------------------------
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
  select
    coalesce(
        nullif(current_setting('request.jwt.claim', true), ''),
        nullif(current_setting('request.jwt.claims', true), '')
    )::jsonb
$function$;

-- Utilitários do teste (fora de public)
CREATE SCHEMA sb;
-- Snapshot do catálogo de policies de public (para comparar antes/depois do rollback)
CREATE FUNCTION sb.snap() RETURNS text LANGUAGE sql AS $$
  select string_agg(format('%s|%s|%s|%s|%s|%s|%s', tablename, policyname, permissive, roles, cmd, qual, with_check),
                    E'\n' order by tablename, policyname)
    from pg_policies where schemaname = 'public'
$$;
-- Executa SQL arbitrário como <papel>/<claims>, desfaz e devolve ok | negado (42501) | erro.
CREATE FUNCTION sb.exec(p_papel text, p_claims text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_state text; v_res text;
BEGIN
  BEGIN
    PERFORM set_config('request.jwt.claims', p_claims, true);
    PERFORM set_config('role', p_papel, true);
    EXECUTE p_sql;
    v_res := 'ok';
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = '__volta__';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> '__volta__' THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
      v_res := CASE WHEN v_state = '42501' THEN 'negado' ELSE 'erro ' || v_state || ': ' || SQLERRM END;
    END IF;
  END;
  RETURN v_res;
END $$;
-- Executa S/I/U/D numa tabela como <papel>/<claims>, desfaz tudo e devolve "S=<n> I=<ok|negado> U=<n> D=<n>".
-- Cada tabela do sandbox tem 2 linhas e colunas (id uuid default, c text).
CREATE FUNCTION sb.matriz(p_papel text, p_claims text, p_tab text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_s int; v_i text; v_u int; v_d int; v_state text;
BEGIN
  BEGIN
    PERFORM set_config('request.jwt.claims', p_claims, true);
    PERFORM set_config('role', p_papel, true);
    EXECUTE format('select count(*) from public.%I', p_tab) INTO v_s;
    BEGIN
      EXECUTE format('insert into public.%I (c) values (%L)', p_tab, 'sandbox');
      v_i := 'ok';
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
      v_i := CASE WHEN v_state = '42501' THEN 'negado' ELSE 'erro ' || v_state || ': ' || SQLERRM END;
    END;
    EXECUTE format('update public.%I set c = c || %L where c <> %L', p_tab, '!', 'sandbox');
    GET DIAGNOSTICS v_u = ROW_COUNT;
    EXECUTE format('delete from public.%I where c <> %L', p_tab, 'sandbox');
    GET DIAGNOSTICS v_d = ROW_COUNT;
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = '__volta__';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> '__volta__' THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
      RETURN 'erro ' || v_state || ': ' || SQLERRM;
    END IF;
  END;
  RETURN format('S=%s I=%s U=%s D=%s', v_s, v_i, v_u, v_d);
END $$;
EOF

# ---- 13 tabelas com RLS + as policies EXATAS de produção (pg_policies 2026-11-28) -----------------
for t in "${TABELAS[@]}"; do
  if [[ "$t" == coleta_runs ]]; then
    # coleta_runs: colunas reais (o teste pós-aplicação insere/altera aqui)
    psql_ -d sandbox -c "CREATE TABLE public.coleta_runs (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(), rotina text NOT NULL DEFAULT 'x', started_at timestamptz NOT NULL DEFAULT now(),
      finished_at timestamptz, status text NOT NULL DEFAULT 'running'
        CHECK (status = ANY (ARRAY['running','sucesso','erro','erro_parcial'])),
      itens_ok integer NOT NULL DEFAULT 0, itens_erro integer NOT NULL DEFAULT 0, duracao_ms integer, detalhe jsonb,
      created_at timestamptz DEFAULT now(), c text)"
  else
    psql_ -d sandbox -c "CREATE TABLE public.$t (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), c text)"
  fi
  psql_ -d sandbox -c "INSERT INTO public.$t (id, c) VALUES ('00000000-0000-0000-0000-000000000001', 'a'), (gen_random_uuid(), 'b');
                       ALTER TABLE public.$t ENABLE ROW LEVEL SECURITY"
done
# uma linha de coleta_runs fora de 'running' (o teste pós-aplicação usa essa linha real no ramo "quem não pode")
psql_ -d sandbox -c "UPDATE public.coleta_runs SET status = 'sucesso' WHERE c = 'a'"
# cadeia de trigger INVOKER como em prod (trg_partes_qtd_* → recalcula_qtd_partes_ativas → UPDATE incidentes):
# a escrita do crawler em partes precisa passar também pela RLS de incidentes
psql_ -d sandbox <<'EOT'
create function public.sb_partes_toca_incidentes() returns trigger language plpgsql as $$
begin update public.incidentes set c = c; return null; end $$;
create trigger sb_partes_toca_incidentes after insert on public.partes for each statement
  execute function public.sb_partes_toca_incidentes();
EOT

psql_ -d sandbox <<'EOF'
create policy admin_all_andamentos on public.andamentos as permissive for all to authenticated using (true) with check (true);
create policy admin_all_classificacao_regras on public.classificacao_regras as permissive for all to authenticated using (true);
create policy admin_all_coleta_config on public.coleta_config as permissive for all to authenticated using (true);
create policy coleta_runs_authenticated_all on public.coleta_runs as permissive for all to authenticated using (true) with check (true);
create policy admin_all_cumprimentos on public.cumprimentos as permissive for all to authenticated using (true) with check (true);
create policy djen_advogados_authenticated_all on public.djen_advogados as permissive for all to authenticated using (true) with check (true);
create policy djen_depre_authenticated_all on public.djen_depre as permissive for all to authenticated using (true) with check (true);
create policy djen_dias_authenticated_all on public.djen_dias as permissive for all to authenticated using (true) with check (true);
create policy djen_link_diag_authenticated_all on public.djen_link_diag as permissive for all to authenticated using (true) with check (true);
create policy eproc_pendentes_authenticated_all on public.eproc_pendentes as permissive for all to authenticated using (true) with check (true);
create policy admin_all_incidentes on public.incidentes as permissive for all to authenticated using (true) with check (true);
create policy admin_all_partes on public.partes as permissive for all to authenticated using (true) with check (true);
create policy admin_all_processos on public.processos as permissive for all to authenticated using (true) with check (true);
-- policies de controle fora do escopo (não podem mudar): anon insert com with_check true e admin-only
create table public.funnel_events (id uuid primary key default gen_random_uuid(), c text);
alter table public.funnel_events enable row level security;
create policy anon_insert_funnel on public.funnel_events as permissive for insert to anon with check (true);
create table public.leads (id uuid primary key default gen_random_uuid(), c text);
alter table public.leads enable row level security;
create policy leads_admin_only on public.leads as permissive for all to authenticated
  using (((auth.jwt() -> 'app_metadata'::text) ->> 'role'::text) = 'admin'::text)
  with check (((auth.jwt() -> 'app_metadata'::text) ->> 'role'::text) = 'admin'::text);
EOF

ANTES="$(val "select sb.snap()")"
eq "$(val "select count(*) from pg_policies where schemaname='public' and qual='true' and 'authenticated'=any(roles)")" "13" "antes: 13 policies abertas (como prod)"
eq "$(val "select sb.matriz('authenticated', '$PARCEIRO', 'processos')")" "S=2 I=ok U=2 D=2" "antes: parceiro lê/escreve processos (o furo)"

# ---- 1. Sem o helper da FOR-221 → aborta sem mudar nada --------------------------------------------
if psql_ -d sandbox -f "$SQL" >"$TMP/sem_helper.log" 2>&1; then falha "aplicou sem is_admin_or_crawler()"; fi
grep -q "Aplique a FOR-221" "$TMP/sem_helper.log" && ok "sem helper: aborta com mensagem clara" || { cat "$TMP/sem_helper.log"; falha "mensagem"; }
eq "$(val "select sb.snap() = \$s\$$ANTES\$s\$")" "t" "sem helper: catálogo de policies intacto"

# ---- 2. Helpers idênticos aos da FOR-221 -----------------------------------------------------------
psql_ -d sandbox <<'EOF'
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public
as $$
  select coalesce(auth.jwt() ->> 'role', '') = 'service_role'
      or coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'admin'
$$;
create or replace function public.is_admin_or_crawler()
returns boolean language sql stable security definer set search_path = public
as $$
  select public.is_admin()
      or coalesce(auth.jwt() -> 'app_metadata' ->> 'role', '') = 'crawler'
$$;
revoke all on function public.is_admin(), public.is_admin_or_crawler() from public, anon, authenticated;
grant execute on function public.is_admin(), public.is_admin_or_crawler() to authenticated, service_role;
EOF

# ---- 2b. Helper existe mas authenticated sem EXECUTE → aborta ---------------------------------------
psql_ -d sandbox -c "revoke execute on function public.is_admin_or_crawler() from authenticated"
if psql_ -d sandbox -f "$SQL" >"$TMP/sem_grant.log" 2>&1; then falha "aplicou sem EXECUTE p/ authenticated"; fi
grep -q "authenticated não tem EXECUTE" "$TMP/sem_grant.log" && ok "sem EXECUTE: aborta com mensagem clara" || { cat "$TMP/sem_grant.log"; falha "mensagem"; }
eq "$(val "select sb.snap() = \$s\$$ANTES\$s\$")" "t" "sem EXECUTE: catálogo de policies intacto"
psql_ -d sandbox -c "grant execute on function public.is_admin_or_crawler() to authenticated"

# ---- 3. Aplica ------------------------------------------------------------------------------------
psql_ -d sandbox -f "$SQL" >"$TMP/apply.log"
eq "$(val "select count(*) from pg_policies where schemaname='public' and policyname like '%\_admin\_ou\_crawler'")" "13" "aplicado: 13 policies *_admin_ou_crawler"
eq "$(val "select count(*) from pg_policies where schemaname='public' and (qual='true' or with_check='true') and 'authenticated'=any(roles)")" "0" "aplicado: nenhuma policy true p/ authenticated"
eq "$(val "select count(*) from pg_policies where schemaname='public' and policyname in ('anon_insert_funnel','leads_admin_only')")" "2" "policies fora do escopo intocadas"
DEPOIS="$(val "select sb.snap()")"

# ---- 4. Matriz de acesso nas 13 tabelas -----------------------------------------------------------
for t in "${TABELAS[@]}"; do
  eq "$(val "select sb.matriz('authenticated', '$ADMIN', '$t')")"    "S=2 I=ok U=2 D=2"     "$t admin"
  eq "$(val "select sb.matriz('authenticated', '$CRAWLER', '$t')")"  "S=2 I=ok U=2 D=2"     "$t crawler"
  eq "$(val "select sb.matriz('service_role', '$SERVICE', '$t')")"   "S=2 I=ok U=2 D=2"     "$t service_role"
  eq "$(val "select sb.matriz('authenticated', '$PARCEIRO', '$t')")" "S=0 I=negado U=0 D=0" "$t parceiro"
  eq "$(val "select sb.matriz('authenticated', '$SEMPAPEL', '$t')")" "S=0 I=negado U=0 D=0" "$t login sem papel"
  eq "$(val "select sb.matriz('anon', '$ANON', '$t')")"              "S=0 I=negado U=0 D=0" "$t anon"
done
# upsert (caminho real do worker): INSERT ... ON CONFLICT DO UPDATE
UPS="insert into public.processos (id, c) values ('00000000-0000-0000-0000-000000000001', 'up') on conflict (id) do update set c = excluded.c"
eq "$(val "select sb.exec('authenticated', '$CRAWLER', \$q\$$UPS\$q\$)")"  "ok"     "upsert crawler"
eq "$(val "select sb.exec('authenticated', '$PARCEIRO', \$q\$$UPS\$q\$)")" "negado" "upsert parceiro"
# cadeia de trigger invoker partes → incidentes, como crawler
eq "$(val "select sb.exec('authenticated', '$CRAWLER', \$q\$insert into public.partes (c) values ('t'); do \$d\$ begin if (select count(*) from public.incidentes where c = 'a') <> 1 then raise exception 'x'; end if; end \$d\$\$q\$)")" "ok" "crawler insere partes (trigger invoker atualiza incidentes)"
# JWT sem claims (authenticated sem request.jwt.claims) também nega
eq "$(val "select sb.matriz('authenticated', '', 'incidentes')")" "S=0 I=negado U=0 D=0" "authenticated sem claims"
# o parceiro não consegue "mudar" uma linha para dentro (WITH CHECK) nem ler via UPDATE ... RETURNING
eq "$(val "select sb.matriz('authenticated', '$PARCEIRO', 'leads')")" "S=0 I=negado U=0 D=0" "controle: leads admin-only continua igual"

# ---- 5. InitPlan: a função roda 1x por statement, não por linha -------------------------------------
PLANO="$(psql_ -d sandbox -At <<EOF
begin;
select set_config('request.jwt.claims', '$CRAWLER', true);
set local role authenticated;
explain (costs off) select * from public.incidentes;
rollback;
EOF
)"
grep -q "InitPlan" <<<"$PLANO" && ok "plano usa InitPlan para is_admin_or_crawler()" || { echo "$PLANO"; falha "sem InitPlan"; }

# ---- 6. Teste pós-aplicação (arquivo do SQL Editor) -------------------------------------------------
psql_ -d sandbox -f "$TESTE" >"$TMP/teste.log" 2>&1 || true
grep -q "FOR-225 TESTE: 0 falha(s)" "$TMP/teste.log" && ok "teste pós-aplicação: 0 falha(s)" || { cat "$TMP/teste.log"; falha "teste pós-aplicação"; }
echo "--- relatório do teste pós-aplicação (sandbox) ---"; sed -n '/FOR-225 TESTE/,/CONTEXT/p' "$TMP/teste.log" | grep -v CONTEXT | head -60
eq "$(val "select count(*) from public.coleta_runs where rotina = '__for225_teste__'")" "0" "teste pós-aplicação não deixou escrita"
eq "$(val "select count(*) from public.coleta_runs")" "2" "teste pós-aplicação não apagou linha real"
eq "$(val "select count(*) from public.coleta_runs where c = 'a' and status = 'sucesso'")" "1" "linha real usada no ramo 'quem não pode' intacta"
grep -q "insert=negado update=0 delete=0" "$TMP/teste.log" && ok "ramo UPDATE/DELETE de linha real executou (0 linhas)" || falha "ramo de linha real não executou"

# ---- 7. Idempotência ------------------------------------------------------------------------------
psql_ -d sandbox -f "$SQL" >/dev/null
eq "$(val "select sb.snap() = \$s\$$DEPOIS\$s\$")" "t" "reaplicar: mesmo catálogo (idempotente)"

# ---- 8. ROLLBACK do cabeçalho → catálogo idêntico ao de antes ---------------------------------------
sed -n '/^-- ROLLBACK-BEGIN$/,/^-- ROLLBACK-END$/p' "$SQL" | sed '1d;$d' | sed 's/^-- //' >"$TMP/rollback.sql"
[[ "$(grep -c '^create policy' "$TMP/rollback.sql")" == 13 ]] || falha "rollback extraído não tem 13 create policy"
psql_ -d sandbox -f "$TMP/rollback.sql" >/dev/null
eq "$(val "select sb.snap() = \$s\$$ANTES\$s\$")" "t" "rollback: policies idênticas às de antes"
# o backup gravado pelo apply (1ª execução) = estado de antes; e o rollback do cabeçalho bate com ele
eq "$(val "select count(*) from for225_backup.policies")" "13" "backup: 13 policies de antes (reaplicar não duplicou)"
eq "$(val "with atual as (select tablename::text, policyname::text, permissive, roles::text, cmd, qual, with_check
                          from pg_policies where schemaname='public' and tablename in (select tablename from for225_backup.policies)),
                 bkp as (select tablename, policyname, permissive, roles, cmd, qual, with_check from for225_backup.policies)
            select (select count(*) from (select * from atual except select * from bkp) a)
                 + (select count(*) from (select * from bkp except select * from atual) b)")" "0" "rollback do cabeçalho = backup gravado pelo apply"
eq "$(val "select has_table_privilege('authenticated', 'for225_backup.policies', 'SELECT') or has_table_privilege('anon', 'for225_backup.policies', 'SELECT')")" "f" "backup inacessível para anon/authenticated"
eq "$(val "select sb.matriz('authenticated', '$PARCEIRO', 'processos')")" "S=2 I=ok U=2 D=2" "rollback: comportamento antigo de volta"
# o teste pós-aplicação não é vácuo: com as policies antigas ele acusa falhas (parceiro/sem papel leem e escrevem)
psql_ -d sandbox -f "$TESTE" >"$TMP/teste_antigo.log" 2>&1 || true
grep -qE "FOR-225 TESTE: [1-9][0-9]* falha\(s\)" "$TMP/teste_antigo.log" \
  && ok "teste pós-aplicação acusa as policies antigas ($(grep -oE '[0-9]+ falha\(s\)' "$TMP/teste_antigo.log"))" \
  || { cat "$TMP/teste_antigo.log"; falha "teste pós-aplicação não detectou policies abertas"; }
psql_ -d sandbox -f "$TMP/rollback.sql" >/dev/null
eq "$(val "select sb.snap() = \$s\$$ANTES\$s\$")" "t" "rollback reexecutado: idempotente"

# ---- 9. Reaplica depois do rollback -------------------------------------------------------------------
psql_ -d sandbox -f "$SQL" >/dev/null
eq "$(val "select sb.snap() = \$s\$$DEPOIS\$s\$")" "t" "reaplicar após rollback: mesmo estado"

echo "✔ FOR-225 sandbox: tudo OK"
