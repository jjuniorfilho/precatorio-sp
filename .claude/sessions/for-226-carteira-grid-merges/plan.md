# FOR-226 — grid com `p_carteira_id`, guard admin-ou-parceiro e merges que repontam itens

Se você está trabalhando nesta feature, atualize este plan.md conforme progride.
Fases sequenciais (cada uma depende da anterior), exceto a FASE 5 (EXPLAIN), que só depende da FASE 1.

## FASE 1 — Definições vivas [Completada ✅]

### Capturar e conferir [Completada ✅]
- `sql/sandbox/for226_live_defs/*.sql` com o texto exato de `pg_get_functiondef` (md5 do arquivo = md5 em prod).
- `md5(prosrc)` de prod registrado no README, para a checagem de drift do apply e do sandbox.

## FASE 2 — SQL 3 (grid + guard) [Completada ✅]

### `sql/2026-11-28_for220_3_grid_p_carteira_id.sql` [Completada ✅]
- Cabeçalho: porquê, dependências, ordem (FOR-222 1 → 2 → 3 → 4), conferência, ROLLBACK entre `ROLLBACK-BEGIN/END`.
- Pré-requisitos e drift (md5 do prosrc ou marcador FOR-226) num `DO` inicial.
- Backup `for221_backup.for226_funcoes` (1ª execução).
- `assert_admin_or_parceiro()`, `_carteira_incidente_ids(uuid)` + ACL (só service_role).
- `drop` assinatura antiga + `create or replace` nova de buscar/contar; grants.
- `create or replace` das `partes_passivas_*` com guard novo.
- Classificação: check ampliado, classe `admin_ou_parceiro`, helpers novos.
- Auto-checagem final (anon sem EXECUTE, authenticated com EXECUTE nas 4, guard presente, assinaturas antigas ausentes).

### Ajustar `for221_2_teste_pos_aplicacao.sql` [Completada ✅]
- Parceiro na grid: `ok` se a classe nova existe; `forbidden` antes.
- Varredura inclui `admin_ou_parceiro` (sem papel + crawler → forbidden).

## FASE 3 — SQL 4 (merges) [Completada ✅]
- `sql/2026-11-28_for220_4_merges_repontam_carteira.sql`: pré-requisitos, drift, backup, 4 `create or replace`, auto-checagem (guard FOR-221 mantido, ACL igual, marcador presente), ROLLBACK no cabeçalho.

## FASE 4 — Sandbox + teste pós-aplicação [Completada ✅]

### `sql/sandbox/for226_validate_local.sh` (porta 54364) [Completada ✅]
- Schema com as colunas usadas por `_where`/buscar/merges; papéis e default ACL como prod; definições vivas; `for221_1` real (modo sandbox: helpers, classificação, ACL); SQL 1+2 da FOR-222 reais.
- Conferir `md5(prosrc)` carregado = prod.
- Cópias instrumentadas `sb.buscar_old/new`, `sb.contar_old/new` (guardam `v_sql` em GUC) → mesmo texto e mesmo resultado em N combinações de filtro.
- Cenários: carteira (avulsos ∪ processo, incidente novo, sem duplicata, filtros, vazia), papéis, merges, `for221_2` passando antes e depois, idempotência, rollback extraído do cabeçalho (defs voltam exatas).

### `sql/2026-11-28_for220_3e4_teste_pos_aplicacao.sql` [Completada ✅]
- `DO` + `RAISE EXCEPTION`; parceiro/admin/crawler/sem papel/anon nas 4; carteira se existir; catálogo dos merges. Rodado também no sandbox.

## FASE 5 — EXPLAIN em prod (só leitura) [Completada ✅]
- Gerar no sandbox o texto das queries (definição viva) para: sem filtro; `fase='oc'`; ofício desde 2026-11-01; carteira com 3 uuids.
- `EXPLAIN` (sem ANALYZE) via MCP. Carteira tem de usar `incidentes_pkey`.

## FASE 6 — Revisão e PR [Completada ✅]
- fleet-gate + code-reviewer (1 subagente por vez), pre-pr, PR para `main`. Descrição neutra (repo público).

### Comentários:
- Os textos novos das funções foram gerados a partir dos arquivos vivos por substituições exatas (cada âncora casou 1 vez); o sandbox prova que, revertendo o bloco da carteira, a declaração `v_ids` e o guard, o corpo é o vivo exato.
- Sandbox: 100 checagens ✔ (após pre-pr) (`sql/sandbox/for226_validate_local.sh`). Comparação viva × nova do ramo nulo: 186 chamadas (31 combinações de filtro × 5 paginações + contar), SQL gerado byte a byte igual e mesmo resultado.
- `FOR226_DUMP_DIR=<dir> sql/sandbox/for226_validate_local.sh` grava o SQL gerado das buscas de referência (usado no EXPLAIN).
- EXPLAIN em prod (2026-11-29, sem ANALYZE):
  - sem filtro: `Index Scan using idx_incidentes_valor_efetivo`, Limit 51, custo total 1112 (texto gerado idêntico ao vivo → mesmo plano);
  - `fase='oc'`: `idx_incidentes_valor_efetivo` + Filter fase, Limit custo 35;
  - ofício desde 2026-11-01: `Bitmap Index Scan on idx_incidentes_data_oficio_expedido` + sort de `valor_acao + 0`, custo 4321;
  - carteira (3 uuids aleatórios): `Index Scan using incidentes_pkey` (Index Cond id = ANY), custo total 65; contar: pkey, custo 16;
  - helper `_carteira_incidente_ids`: `carteira_itens_*_uidx` + `idx_incidentes_processo_id`.
- Achado de teste: `string_agg(... order by 1)` ordena por constante, não pela 1ª coluna; corrigido no sandbox.
- Code review (code-reviewer, 2026-11-29). Aplicado:
  - `notify pgrst, 'reload schema'` no SQL 3 e no rollback dele, porque a assinatura muda;
  - checagem de drift por md5 {vivo, desta versão}, sem confiar no marcador; sandbox cobre a reaplicação sobre a versão alterada por fora;
  - rollback com ACL nula volta ao default;
  - condição inócua removida do teste 3e4.
  Sandbox: 90 ✔.
- **Decisões de 2026-11-29, aplicadas no SQL 4:**
  - `merge_legado_cumprimento_para_principal` (decisão do humano): o item "processo inteiro" do processo atual vira itens avulsos dos incidentes que estavam nele, capturados antes do `update incidentes`. O item processo sai. Não vira "principal inteiro".
    - A conversão ignora `max_itens` (decisão do lead): é ação do sistema e o merge do crawler não pode falhar por limite.
  - Nos 4 merges (decisão do lead): `insert ... select ... on conflict do nothing` com o id real, e o cascade do delete remove os itens do legado.
    - Nunca levanta 23505, nem em corrida com `carteira_adicionar`.
    - O item novo herda o `created_at` do legado; se o destino já existia, fica a data dele.
  - Sandbox: 107 ✔. Cobre a conversão em avulsos com `max_itens` estourado, o real já presente no destino nos 4 merges, uma corrida real entre 2 sessões (o merge espera a transação concorrente e termina sem erro) e o `created_at` preservado.
- `_carteira_acesso` não aceita chamada interna sem JWT: com `p_carteira_id`, o SQL Editor ou o cron recebem `forbidden`. É coerente com as RPCs `carteira_*`.
- Pre-PR, 2026-11-29:
  - master-docs-checker: alinhado. Os ajustes em relação ao §3/§6 da FOR-220 foram registrados no architecture.md.
  - test-planner: o sandbox ganhou estes cenários:
    - carteira grande (processo com 20 mil incidentes: contar, paginação, PK);
    - carteira combinada com busca por número, advogado e OAB;
    - dedupe nos 4 merges;
    - item avulso de incidente de processo mergeado;
    - merge repetido = no-op.
  - Teste 3e4: confere no catálogo dono/RLS de `carteiras`/`carteira_itens` e escolhe a carteira com mais itens.
  - Em prod, 2026-11-29: `postgres` é dono das tabelas e das funções, com `rolbypassrls`; nenhuma tabela tem FORCE RLS.
- PR aberto: https://github.com/jjuniorfilho/precatorio-sp/pull/63 (base main). SQL não aplicado.
