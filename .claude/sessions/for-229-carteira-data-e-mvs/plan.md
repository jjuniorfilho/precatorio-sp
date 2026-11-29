# FOR-229 — Carteira: data "na carteira desde" + fechar leitura não-admin sem RLS

Se você está trabalhando nesta feature, certifique-se de atualizar este arquivo plan.md conforme progride.
Fases sequenciais (cada uma depende da anterior); dentro da fase 3 os cenários do sandbox podem ser escritos junto
com os arquivos das fases 1 e 2.

## FASE 1 — SQL 1: data na carteira [Não Iniciada ⏳]

### `sql/2026-11-29_for229_1_carteira_data.sql` [Não Iniciada ⏳]
- Cabeçalho (por quê, o que faz, ordem, ROLLBACK entre marcadores).
- Pré-requisitos; drift por md5 do `prosrc` (vivo × novo) + retorno de `carteira_marcas`.
- Backup `for221_backup.for229_funcoes`.
- `drop` + `create` de `carteira_marcas` (5 colunas, `distinct on`), grants.
- `create or replace` de `carteira_mover_item` com `created_at = now()` no ramo movido.
- Auto-checagem (colunas, ACL).

### Comentários:

## FASE 2 — SQL 2 e 2b: fechar leitura [Não Iniciada ⏳]

### `sql/2026-11-29_for229_2_fecha_leitura_nao_admin.sql` [Não Iniciada ⏳]
- Pré-requisitos (`assert_admin`, `for221_backup.classificacao`).
- RPC `resumo_descobertas_mv()` com guard; grants; classificação `admin`.
- Revoke em `mv_processos_agrupado`, `mv_advogado_carteira`, `backfill_numero_depre_estado`, `backfill_valor_depre_estado`
  (de anon e authenticated); em `mv_resumo_descobertas` tudo menos SELECT de authenticated (anon tudo);
  sequências `djen_*_id_seq`: tudo de anon, UPDATE de authenticated. Cada objeto com `to_regclass` (ausente = pula com notice).
- Auto-checagem. ROLLBACK no cabeçalho (re-grant do estado anterior; drop da RPC; tira da classificação).

### `sql/2026-11-29_for229_2b_fecha_mv_resumo_descobertas.sql` [Não Iniciada ⏳]
- Aborta se a RPC não existir. `revoke select on mv_resumo_descobertas from authenticated`. ROLLBACK no cabeçalho.

### Comentários:

## FASE 3 — Testes [Não Iniciada ⏳]

### `sql/2026-11-29_for229_teste_pos_aplicacao.sql` [Não Iniciada ⏳]
- DO com RAISE EXCEPTION final; catálogo + chamadas leves por papel.

### `sql/sandbox/for229_validate_local.sh` [Não Iniciada ⏳]
- Porta 54365. FOR-221 real (modo sandbox), FOR-222 SQL 1/2 reais (md5 = prod), objetos com ACL de prod, arquivos 1/2/2b.
- Cenários: ver architecture.md §4.

### Ajuste `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql` [Não Iniciada ⏳]
- Mensagem informativa da contagem de funções executáveis por authenticated.

### Regra em `docs/technical-context/briefing/critical-rules.md` [Não Iniciada ⏳]
- MV/tabela sem RLS nova em `public`: `revoke all ... from anon, authenticated` (leitura via RPC com guard).

### Comentários:

## FASE 4 — Gate, revisão, PR [Não Iniciada ⏳]
- `fleet-gate.sh`, code-reviewer (1 subagente por vez), pre-pr, PR com base `main`, ordem de aplicação e a linha do
  frontend (`src/lib/api/processos.ts:144`).
