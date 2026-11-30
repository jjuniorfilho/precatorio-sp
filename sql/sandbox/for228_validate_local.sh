#!/usr/bin/env bash
#
# FOR-228 — valida num Postgres local descartável:
#   sql/2026-11-30_for228_mv_advogado_carteira_refresh.sql   (migration)
#   sql/2026-11-30_for228_teste_pos_aplicacao.sql           (teste pós-aplicação)
#   o bloco ROLLBACK-BEGIN/END da migration
#
# O pg_cron não existe no Postgres local: o schema `cron` é simulado com o comportamento que a migration usa
# (pg_cron 1.6: schedule(nome, agenda, comando) atualiza o job de mesmo nome; unschedule(nome) erra se não existe).
# A MV tem a mesma forma de chave da de produção (adv_key = coalesce(oab, 'NOME:' || upper(nome))) e os 3 jobs são
# criados com os comandos exatos de produção de 2026-11-30.
#
# NÃO toca produção. Requer PostgreSQL 15+. Uso: sql/sandbox/for228_validate_local.sh
set -euo pipefail

PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@15/bin}"
PORT="${PORT_SANDBOX:-54366}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SQL="$ROOT/sql/2026-11-30_for228_mv_advogado_carteira_refresh.sql"
TESTE="$ROOT/sql/2026-11-30_for228_teste_pos_aplicacao.sql"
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
# roda o teste pós-aplicação e devolve a mensagem do RAISE (o relatório)
relatorio() { psql_ -d sandbox -f "$TESTE" 2>&1 || true; }
# estado dos jobs: nome|agenda|comando, ordenado
jobs() { val "select string_agg(jobname || '|' || schedule || '|' || btrim(command), E'\n' order by jobname) from cron.job"; }
indice() { val "select count(*) from pg_indexes where indexname = 'mv_advogado_carteira_adv_key_uidx'"; }

"$PGBIN/initdb" -D "$TMP/data" --auth=trust -U postgres >/dev/null
"$PGBIN/pg_ctl" -D "$TMP/data" -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" -l "$TMP/pg.log" -w start >/dev/null
psql_ -c "CREATE DATABASE sandbox" postgres

psql_ -d sandbox <<'EOF'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

-- ---- pg_cron simulado -------------------------------------------------------------------------------------
CREATE SCHEMA cron;
CREATE TABLE cron.job (
  jobid bigserial PRIMARY KEY, schedule text NOT NULL, command text NOT NULL, nodename text DEFAULT 'localhost',
  nodeport int DEFAULT 5432, database text DEFAULT 'postgres', username text DEFAULT 'postgres',
  active boolean DEFAULT true, jobname text UNIQUE);
CREATE TABLE cron.job_run_details (
  jobid bigint, runid bigserial PRIMARY KEY, job_pid int, database text, username text, command text, status text,
  return_message text, start_time timestamptz, end_time timestamptz);
CREATE FUNCTION cron.schedule(job_name text, schedule text, command text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v bigint;
BEGIN
  INSERT INTO cron.job (jobname, schedule, command) VALUES (job_name, schedule, command)
  ON CONFLICT (jobname) DO UPDATE SET schedule = excluded.schedule, command = excluded.command   -- não mexe em active
  RETURNING jobid INTO v;
  RETURN v;
END $$;
CREATE FUNCTION cron.alter_job(job_id bigint, schedule text DEFAULT NULL, command text DEFAULT NULL,
  database text DEFAULT NULL, username text DEFAULT NULL, active boolean DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE cron.job j SET schedule = coalesce(alter_job.schedule, j.schedule), command = coalesce(alter_job.command, j.command),
         active = coalesce(alter_job.active, j.active)
   WHERE j.jobid = alter_job.job_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Job % does not exist', job_id; END IF;
END $$;
CREATE FUNCTION cron.unschedule(job_name text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM cron.job WHERE jobname = job_name;
  IF NOT FOUND THEN RAISE EXCEPTION 'could not find valid entry for job ''%''', job_name; END IF;
  RETURN true;
END $$;

-- ---- MV com a mesma forma de chave da produção -------------------------------------------------------------
CREATE TABLE public.partes_sb (oab_normalizada text, advogado_nome text NOT NULL, valor numeric);
INSERT INTO public.partes_sb VALUES
  ('SP123456', 'Ana', 10), ('SP123456', 'Ana Souza', 5), (NULL, 'Bruno', 7), (NULL, 'bruno', 1), ('RJ1', 'Caio', 3);
CREATE MATERIALIZED VIEW public.mv_advogado_carteira AS
  SELECT coalesce(oab_normalizada, 'NOME:' || upper(advogado_nome)) AS adv_key,
         max(advogado_nome) AS advogado_nome, sum(valor) AS valor_total
    FROM public.partes_sb GROUP BY 1;
GRANT SELECT ON public.mv_advogado_carteira TO authenticated;   -- para provar que o revoke da migration age

CREATE FUNCTION public.refresh_mv_advogado_carteira() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
  SET search_path = public AS $$ begin refresh materialized view concurrently public.mv_advogado_carteira; end; $$;
CREATE FUNCTION public.refresh_mv_advogados() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
  SET search_path = public AS $$ BEGIN REFRESH MATERIALIZED VIEW CONCURRENTLY mv_advogado_carteira; END; $$;
REVOKE ALL ON FUNCTION public.refresh_mv_advogado_carteira(), public.refresh_mv_advogados() FROM PUBLIC;

-- os 3 jobs como em produção (2026-11-30), na ordem dos jobids 6, 7, 8
SELECT cron.schedule('refresh-mv-advogados', '15 * * * *', ' SELECT public.refresh_mv_advogados(); ');
SELECT cron.schedule('refresh-advogados', '*/30 * * * *', 'refresh materialized view mv_advogado_carteira');
SELECT cron.schedule('refresh-mv-advogado-carteira', '0 12 * * *', 'select public.refresh_mv_advogado_carteira();');
EOF
JOBS_ANTES="$(jobs)"
JOBID8="$(val "select jobid from cron.job where jobname = 'refresh-mv-advogado-carteira'")"

echo "== estado de produção reproduzido"
contem "$(psql_ -d sandbox -c 'select public.refresh_mv_advogado_carteira()' 2>&1 || true)" \
  "cannot refresh materialized view" "refresh concorrente falha sem índice (o erro de produção)"
R="$(relatorio)"
contem "$R" "FOR-228 TESTE: 5 falha(s)" "teste pós-aplicação acusa o estado antigo (5 falhas)"

echo "== (c) duplicata em adv_key aborta sem mudar nada"
psql_ -d sandbox -c "create table public.mv_dup_backup as select * from public.mv_advogado_carteira" \
  -c "alter materialized view public.mv_advogado_carteira rename to mv_advogado_carteira_ok" \
  -c "create materialized view public.mv_advogado_carteira as select adv_key, advogado_nome, valor_total from public.mv_advogado_carteira_ok union all select 'SP123456', 'x', 0"
contem "$(psql_ -d sandbox -f "$SQL" 2>&1 || true)" "1 adv_key duplicada(s)" "migration aborta com a contagem de duplicatas"
eq "$(indice)" "0" "índice não criado"
eq "$(jobs)" "$JOBS_ANTES" "jobs intactos depois do abort"
psql_ -d sandbox -c "drop materialized view public.mv_advogado_carteira" \
  -c "alter materialized view public.mv_advogado_carteira_ok rename to mv_advogado_carteira" -c "drop table public.mv_dup_backup"

echo "== (f) job com username diferente aborta sem mudar nada"
psql_ -d sandbox -c "update cron.job set username = 'outro' where jobname = 'refresh-advogados'"
contem "$(psql_ -d sandbox -f "$SQL" 2>&1 || true)" "username diferente" "migration aborta com username divergente"
eq "$(indice)" "0" "índice não criado (transação inteira desfeita)"
eq "$(jobs)" "$JOBS_ANTES" "jobs intactos"
psql_ -d sandbox -c "update cron.job set username = 'postgres' where jobname = 'refresh-advogados'"

echo "== (g) índice com o mesmo nome mas errado aborta"
psql_ -d sandbox -c "create index mv_advogado_carteira_adv_key_uidx on public.mv_advogado_carteira (advogado_nome)"
contem "$(psql_ -d sandbox -f "$SQL" 2>&1 || true)" "não é unique válido" "migration aborta com índice errado de mesmo nome"
eq "$(jobs)" "$JOBS_ANTES" "jobs intactos"
psql_ -d sandbox -c "drop index public.mv_advogado_carteira_adv_key_uidx"

echo "== (h) job 8 desativado é religado"
psql_ -d sandbox -c "update cron.job set active = false where jobname = 'refresh-mv-advogado-carteira'"

echo "== (a) aplicação"
psql_ -d sandbox -f "$SQL" >/dev/null
eq "$(indice)" "1" "índice único criado"
eq "$(val "select indexdef from pg_indexes where indexname = 'mv_advogado_carteira_adv_key_uidx'")" \
  "CREATE UNIQUE INDEX mv_advogado_carteira_adv_key_uidx ON public.mv_advogado_carteira USING btree (adv_key)" "definição do índice"
eq "$(jobs)" "refresh-mv-advogado-carteira|7,37 * * * *|select public.refresh_mv_advogado_carteira();" "um job só, 7,37, wrapper"
eq "$(val "select jobid from cron.job where jobname = 'refresh-mv-advogado-carteira'")" "$JOBID8" "jobid do job 8 preservado"
eq "$(val "select active from cron.job where jobname = 'refresh-mv-advogado-carteira'")" "t" "job religado (estava active=false)"
eq "$(val "select has_table_privilege('authenticated', 'public.mv_advogado_carteira', 'select')")" "f" "revoke da MV aplicado"
psql_ -d sandbox -c "insert into public.partes_sb values ('MG9', 'Davi', 2)" -c "select public.refresh_mv_advogado_carteira()" >/dev/null
# 3 chaves antes (SP123456, NOME:BRUNO — 'Bruno' e 'bruno' colapsam —, RJ1) + MG9 = 4
eq "$(val "select count(*) from public.mv_advogado_carteira")" "4" "refresh concorrente passa e traz a linha nova"
R="$(relatorio)"
contem "$R" "FOR-228 TESTE: 0 falha(s), 6 ok" "teste pós-aplicação: 0 falhas antes do 1º tick"
contem "$R" "ainda não rodou" "teste avisa que o job ainda não rodou"

echo "== (d) teste com execuções simuladas"
CMD="select public.refresh_mv_advogado_carteira();"
# falha ANTIGA do jobid 8 (12:00 UTC, mesmo comando) — produção tem uma por dia desde 27/07: não pode virar ✘
psql_ -d sandbox -c "insert into cron.job_run_details (jobid, command, status, return_message, start_time, end_time) values ($JOBID8, '$CMD', 'failed', 'ERROR: cannot refresh materialized view concurrently', date_trunc('hour', now()) - interval '1 hour', date_trunc('hour', now()) - interval '1 hour')"
R="$(relatorio)"
contem "$R" "FOR-228 TESTE: 0 falha(s), 6 ok" "falha antiga do agendamento 12:00 não conta"
contem "$R" "ainda não rodou" "com só a falha antiga, o teste diz que o job novo ainda não rodou"
psql_ -d sandbox -c "insert into cron.job_run_details (jobid, command, status, start_time, end_time) values ($JOBID8, '$CMD', 'succeeded', date_trunc('hour', now()) - interval '1 hour' + interval '37 min', date_trunc('hour', now()) - interval '1 hour' + interval '39 min')"
contem "$(relatorio)" "FOR-228 TESTE: 0 falha(s), 7 ok" "succeeded no :37 conta como ok"
psql_ -d sandbox -c "insert into cron.job_run_details (jobid, command, status, return_message, start_time, end_time) values ($JOBID8, '$CMD', 'failed', 'ERROR: boom', date_trunc('hour', now()) + interval '7 min', date_trunc('hour', now()) + interval '8 min')"
R="$(relatorio)"
contem "$R" "FOR-228 TESTE: 1 falha(s)" "failed conta como falha"
contem "$R" "ERROR: boom" "relatório traz a mensagem do failed"
psql_ -d sandbox -c "delete from cron.job_run_details"
# pg_cron real: "job startup timeout" entra como failed SEM start_time — tem que contar como falha
psql_ -d sandbox -c "insert into cron.job_run_details (jobid, command, status, return_message, start_time) values ($JOBID8, '$CMD', 'failed', 'job startup timeout', null)"
contem "$(relatorio)" "FOR-228 TESTE: 1 falha(s)" "failed sem start_time (startup timeout) conta como falha"
# execução que escorregou para :08 conta (runid mais novo)
psql_ -d sandbox -c "insert into cron.job_run_details (jobid, command, status, start_time, end_time) values ($JOBID8, '$CMD', 'succeeded', date_trunc('hour', now()) + interval '8 min', date_trunc('hour', now()) + interval '10 min')"
contem "$(relatorio)" "FOR-228 TESTE: 0 falha(s), 7 ok" "succeeded escorregado para :08 conta como ok"
psql_ -d sandbox -c "delete from cron.job_run_details"
# job que só LÊ a MV não conta como refresher; um 2º refresher conta (✘)
psql_ -d sandbox -c "select cron.schedule('leitura-mv', '0 3 * * *', 'select count(*) from mv_advogado_carteira')" >/dev/null
contem "$(relatorio)" "FOR-228 TESTE: 0 falha(s)" "job que só lê a MV não vira falso ✘"
psql_ -d sandbox -c "select cron.schedule('outro-refresh', '0 3 * * *', 'refresh materialized view concurrently public.mv_advogado_carteira')" >/dev/null
contem "$(relatorio)" "✘  um único job" "2º job de refresh é acusado"
psql_ -d sandbox -c "select cron.unschedule('leitura-mv')" -c "select cron.unschedule('outro-refresh')" >/dev/null

echo "== (b) reaplicação (idempotência)"
psql_ -d sandbox -f "$SQL" >/dev/null
eq "$(indice)" "1" "índice continua único"
eq "$(jobs)" "refresh-mv-advogado-carteira|7,37 * * * *|select public.refresh_mv_advogado_carteira();" "jobs iguais depois de reaplicar"

echo "== (e) rollback"
rollback_de "$SQL" | psql_ -d sandbox >/dev/null
eq "$(indice)" "0" "rollback remove o índice"
eq "$(jobs)" "$(printf '%s\n%s\n%s' \
  'refresh-advogados|*/30 * * * *|refresh materialized view mv_advogado_carteira' \
  'refresh-mv-advogado-carteira|0 12 * * *|select public.refresh_mv_advogado_carteira();' \
  'refresh-mv-advogados|15 * * * *|SELECT public.refresh_mv_advogados();')" "rollback restaura os 3 jobs"
psql_ -d sandbox -f "$SQL" >/dev/null
eq "$(jobs)" "refresh-mv-advogado-carteira|7,37 * * * *|select public.refresh_mv_advogado_carteira();" "reaplicar depois do rollback volta ao estado novo"

echo
echo "FOR-228 sandbox: tudo ok"
