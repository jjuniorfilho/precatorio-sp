#!/usr/bin/env bash
# Gera worker-windows-<data>.zip (sem segredos, sem node_modules) a partir de worker-crawler/.
# Uso: cd worker-crawler && npm run build && bash scripts/empacotar-windows.sh
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f dist/supervisor.js ] || { echo "rode 'npm run build' antes" >&2; exit 1; }
OUT="worker-windows-$(date +%Y%m%d)${ENV_PREENCHIDO:+-COM-SEGREDOS}.zip"
STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/infra/windows"
# dist sem testes
rsync -a --exclude '*.test.js' --exclude '_debug_*' --exclude '_verify_*' dist/ "$STAGE/dist/"
cp package.json package-lock.json "$STAGE/"
cp infra/windows/instalar-tarefa.ps1 infra/windows/.env.windows.example infra/windows/LEIA-ME.md "$STAGE/infra/windows/"
cp infra/windows/.env.windows.example "$STAGE/.env.windows.example"
cp infra/windows/instalar.bat infra/windows/iniciar.bat infra/windows/instalar-tarefa.bat "$STAGE/"
# Opcional: ENV_PREENCHIDO=/caminho/.env inclui um .env pronto (CONTÉM SEGREDOS: enviar o zip por canal seguro).
if [ -n "${ENV_PREENCHIDO:-}" ]; then cp "$ENV_PREENCHIDO" "$STAGE/.env"; COM_ENV=1; fi
# garantia: nada que pareça segredo
if [ -z "${COM_ENV:-}" ] && grep -rIlE "eyJ[A-Za-z0-9_-]{20,}|service_role|SUPABASE_SERVICE_ROLE_KEY=.+" "$STAGE" --include='.env*' ; then echo "ABORTADO: segredo no pacote" >&2; exit 1; fi
(cd "$STAGE" && zip -qr "$OLDPWD/$OUT" .)
echo "gerado: $(pwd)/$OUT ($(du -h "$OUT" | cut -f1))"
