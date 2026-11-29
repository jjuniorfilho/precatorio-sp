# FOR-226 — grid com `p_carteira_id`, guard admin-ou-parceiro e merges que repontam itens

Se você está trabalhando nesta feature, atualize este plan.md conforme progride.
Fases sequenciais (cada uma depende da anterior), exceto a FASE 5 (EXPLAIN), que só depende da FASE 1.

## FASE 1 — Definições vivas [Completada ✅]

### Capturar e conferir [Completada ✅]
- `sql/sandbox/for226_live_defs/*.sql` com o texto exato de `pg_get_functiondef` (md5 do arquivo = md5 em prod).
- `md5(prosrc)` de prod registrado no README, para a checagem de drift do apply e do sandbox.

## FASE 2 — SQL 3 (grid + guard) [Não Iniciada ⏳]

### `sql/2026-11-28_for220_3_grid_p_carteira_id.sql` [Não Iniciada ⏳]
- Cabeçalho: porquê, dependências, ordem (FOR-222 1 → 2 → 3 → 4), conferência, ROLLBACK entre `ROLLBACK-BEGIN/END`.
- Pré-requisitos e drift (md5 do prosrc ou marcador FOR-226) num `DO` inicial.
- Backup `for221_backup.for226_funcoes` (1ª execução).
- `assert_admin_or_parceiro()`, `_carteira_incidente_ids(uuid)` + ACL (só service_role).
- `drop` assinatura antiga + `create or replace` nova de buscar/contar; grants.
- `create or replace` das `partes_passivas_*` com guard novo.
- Classificação: check ampliado, classe `admin_ou_parceiro`, helpers novos.
- Auto-checagem final (anon sem EXECUTE, authenticated com EXECUTE nas 4, guard presente, assinaturas antigas ausentes).

### Ajustar `for221_2_teste_pos_aplicacao.sql` [Não Iniciada ⏳]
- Parceiro na grid: `ok` se a classe nova existe; `forbidden` antes.
- Varredura inclui `admin_ou_parceiro` (sem papel + crawler → forbidden).

## FASE 3 — SQL 4 (merges) [Não Iniciada ⏳]
- `sql/2026-11-28_for220_4_merges_repontam_carteira.sql`: pré-requisitos, drift, backup, 4 `create or replace`, auto-checagem (guard FOR-221 mantido, ACL igual, marcador presente), ROLLBACK no cabeçalho.

## FASE 4 — Sandbox + teste pós-aplicação [Não Iniciada ⏳]

### `sql/sandbox/for226_validate_local.sh` (porta 54364) [Não Iniciada ⏳]
- Schema com as colunas usadas por `_where`/buscar/merges; papéis e default ACL como prod; helpers da FOR-221 (texto do `for221_1`, seção 1); SQL 1+2 da FOR-222; definições vivas; classificação mínima.
- Conferir `md5(prosrc)` carregado = prod.
- Cópias instrumentadas `sb.buscar_old/new`, `sb.contar_old/new` (guardam `v_sql` em GUC) → mesmo texto e mesmo resultado em N combinações de filtro.
- Cenários: carteira (avulsos ∪ processo, incidente novo, sem duplicata, filtros, vazia), papéis, merges, `for221_2` passando antes e depois, idempotência, rollback extraído do cabeçalho (defs voltam exatas).

### `sql/2026-11-28_for220_3e4_teste_pos_aplicacao.sql` [Não Iniciada ⏳]
- `DO` + `RAISE EXCEPTION`; parceiro/admin/crawler/sem papel/anon nas 4; carteira se existir; catálogo dos merges. Rodado também no sandbox.

## FASE 5 — EXPLAIN em prod (só leitura) [Não Iniciada ⏳]
- Gerar no sandbox o texto das queries (definição viva) para: sem filtro; `fase='oc'`; ofício desde 2026-11-01; carteira com 3 uuids.
- `EXPLAIN` (sem ANALYZE) via MCP. Carteira tem de usar `incidentes_pkey`.

## FASE 6 — Revisão e PR [Não Iniciada ⏳]
- fleet-gate + code-reviewer (1 subagente por vez), pre-pr, PR para `main`. Descrição neutra (repo público).

### Comentários:
