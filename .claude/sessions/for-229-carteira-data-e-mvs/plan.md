# FOR-229 — Carteira: data "na carteira desde" + fechar leitura não-admin sem RLS

Se você está trabalhando nesta feature, certifique-se de atualizar este arquivo plan.md conforme progride.
Fases sequenciais (cada uma depende da anterior); dentro da fase 3 os cenários do sandbox podem ser escritos junto
com os arquivos das fases 1 e 2.

## FASE 1 — SQL 1: data na carteira [Completada ✅]

### `sql/2026-11-29_for229_1_carteira_data.sql` [Completada ✅]
- Cabeçalho (por quê, o que faz, ordem, ROLLBACK entre marcadores).
- Pré-requisitos; drift por md5 do `prosrc` (vivo × novo) + retorno de `carteira_marcas`.
- Backup `for221_backup.for229_funcoes`.
- `drop` + `create` de `carteira_marcas` (5 colunas, `distinct on`), grants.
- `create or replace` de `carteira_mover_item` com `created_at = now()` no ramo movido.
- Auto-checagem (colunas, ACL).

### Comentários:

## FASE 2 — SQL 2 e 2b: fechar leitura [Completada ✅]

### `sql/2026-11-29_for229_2_fecha_leitura_nao_admin.sql` [Completada ✅]
- Pré-requisitos (`assert_admin`, `for221_backup.classificacao`).
- RPC `resumo_descobertas_mv()` com guard; grants; classificação `admin`.
- Revoke em `mv_processos_agrupado`, `mv_advogado_carteira`, `backfill_numero_depre_estado`, `backfill_valor_depre_estado`
  (de anon e authenticated); em `mv_resumo_descobertas` tudo menos SELECT de authenticated (anon tudo);
  sequências `djen_*_id_seq`: tudo de anon, UPDATE de authenticated. Cada objeto com `to_regclass` (ausente = pula com notice).
- Auto-checagem. ROLLBACK no cabeçalho (re-grant do estado anterior; drop da RPC; tira da classificação).

### `sql/2026-11-29_for229_2b_fecha_mv_resumo_descobertas.sql` [Completada ✅]
- Aborta se a RPC não existir. `revoke select on mv_resumo_descobertas from authenticated`. ROLLBACK no cabeçalho.

### Comentários:

## FASE 3 — Testes [Completada ✅]

### `sql/2026-11-29_for229_teste_pos_aplicacao.sql` [Completada ✅]
- DO com RAISE EXCEPTION final; catálogo + chamadas leves por papel.

### `sql/sandbox/for229_validate_local.sh` [Completada ✅]
- Porta 54365. FOR-221 real (modo sandbox), FOR-222 SQL 1/2 reais (md5 = prod), objetos com ACL de prod, arquivos 1/2/2b.
- Cenários: ver architecture.md §4.

### Ajuste `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql` [Completada ✅]
- Mensagem informativa da contagem de funções executáveis por authenticated.

### Regra em `docs/technical-context/briefing/critical-rules.md` [Completada ✅]
- MV/tabela sem RLS nova em `public`: `revoke all ... from anon, authenticated` (leitura via RPC com guard).

### Comentários:

### Comentários (fases 1–3):
- md5 das versões novas: carteira_marcas `9f30f3a996a0b2cca1fd3d55eec94faa`, carteira_mover_item `329fb17b5edffeeac96f5b2d8cf64841` (aceitos no drift e conferidos na auto-checagem).
- Sandbox `sql/sandbox/for229_validate_local.sh`: TODOS OS CENÁRIOS PASSARAM (FOR-221/222 reais, md5 vivos = prod).
- Revisão (code-reviewer) aplicada: checagem de sequências separada (anon/UPDATE em todas; USAGE só nas djen); varredura
  reconhece variações de `security_invoker` e inclui views no ✔; MAINTAIN (PG 17) conferido; backup de ACL com nome
  qualificado e rollback que falha alto; rollback do SQL 1 refaz a ACL do backup; auto-checagem confere os md5 novos.
- Para o frontend: `adicionado_em` pode vir null (coluna `created_at` aceita null); tratar como "sem data".
- Se o SQL 2 abortar em "ainda tem privilégio", a causa provável é grantor diferente de postgres (REVOKE vira no-op).
- Merges da FOR-226 com `on conflict do nothing` mantêm a data do destino (anterior a esta issue).
- Pre-PR: master-docs-checker (texto funcional, regra §1c com sequência, guard de parceiro na §1b, ponteiro na
  backend-conventions) e test-planner (sandbox: created_at null, mover item processo, admin entre donos + limite,
  4ª sequência, controle de leitor security invoker; teste pós-aplicação confere leitores invoker/views/pg_cron).
  SQL 2 passou a tratar todas as sequências de `public` (hoje só as 3 djen_*). Catálogo de produção conferido:
  nenhum leitor invoker, view dependente ou cron fora de postgres.

## FASE 4 — Gate, revisão, PR [Completada ✅]
PR: https://github.com/jjuniorfilho/precatorio-sp/pull/64
- `fleet-gate.sh`, code-reviewer (1 subagente por vez), pre-pr, PR com base `main`, ordem de aplicação e a linha do
  frontend (`src/lib/api/processos.ts:144`).
