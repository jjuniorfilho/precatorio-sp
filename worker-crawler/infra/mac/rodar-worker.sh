#!/bin/bash
# Uso: rodar-worker.sh <arquivo-env> <log-dir> <porta-http>
# Carrega o env do worker e executa o supervisor (reinicia o worker se cair). Chamado pelo launchd.
set -e
cd "$(dirname "$0")/../.."
set -a; . "./$1"; set +a
export SUPABASE_SERVICE_ROLE_KEY=   # evita a chave service_role antiga do .env; usa login admin + anon key
export LOG_DIR="$2" HTTP_PORT="$3"
exec "$NODE_BIN" dist/supervisor.js
