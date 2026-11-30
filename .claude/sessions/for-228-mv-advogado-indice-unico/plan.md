# FOR-228 — um refresh concorrente para a `mv_advogado_carteira`

Se você está trabalhando nesta feature, certifique-se de atualizar este arquivo plan.md conforme progride.

Ordem: FASE 1 → 2 → 3, sequencial (cada uma depende da anterior). Nenhuma tarefa paralela.

## FASE 1 [Completada ✅]

SQL da migration + teste pós-aplicação.

### Migration `sql/2026-11-30_for228_mv_advogado_carteira_refresh.sql` [Completada ✅]

- Cabeçalho: problema, diagnóstico (3 jobs, falhas desde 2026-07-27), como aplicar (fora de :00/:30), rollback.
- `begin; set local lock_timeout='5s'; set local statement_timeout='120s';`
- Guard de duplicata em `adv_key` (raise com contagem).
- `create unique index if not exists mv_advogado_carteira_adv_key_uidx … (adv_key)`.
- `revoke all … from anon, authenticated` (1c).
- Jobs: unschedule `refresh-mv-advogados` e `refresh-advogados` se existirem; `cron.schedule('refresh-mv-advogado-carteira',
  '7,37 * * * *', 'select public.refresh_mv_advogado_carteira();')`.
- `commit;`. Bloco `-- ROLLBACK-BEGIN/END` comentado que recria os 3 jobs como estavam e dropa o índice.

### Teste `sql/2026-11-30_for228_teste_pos_aplicacao.sql` [Completada ✅]

1 `DO` terminando em `RAISE EXCEPTION 'FOR-228 TESTE: N falha(s)…'`. Checa: índice existe, é único, sem predicado, só
`adv_key`; exatamente 1 job em `cron.job` cujo comando cita `mv_advogado_carteira`/wrappers, ativo, agenda `7,37 * * * *`;
jobs 6/7 ausentes; MV sem grant para anon/authenticated; wrapper sem EXECUTE para anon/authenticated; info: última
execução do job consolidado (`succeeded`/`failed`/ainda não rodou) — `failed` conta como falha.

## FASE 1 · Comentários

- pg_cron em produção é 1.6.4: `cron.schedule` com nome existente atualiza o job (jobid 8 preservado).
- Premissa conferida em produção (só leitura, 2026-11-30): 84.319 linhas = 84.319 `adv_key` distintas, 0 nulas.
- O teste pós-aplicação só conta o `job_run_details` com o comando novo, para não pegar as falhas antigas do jobid 8.

## FASE 2 [Completada ✅]

Validação local (Postgres 15 descartável, `sql/sandbox/for228_validate_local.sh`).

### Sandbox [Completada ✅]

- Papéis Supabase, schema `cron` simulado (`cron.job`, `cron.job_run_details`, `schedule` upsert por nome, `unschedule`
  que erra se não existe — igual ao pg_cron), MV com o mesmo formato de chave, os 3 jobs com os comandos de produção.
- Casos: (a) aplica → índice + 1 job; `refresh concurrently` passa; (b) reaplica (idempotência); (c) MV com `adv_key`
  duplicada → migration aborta com a mensagem do guard e nada muda; (d) teste pós-aplicação → `0 falha(s)` (com um
  `succeeded` simulado) e acusa falha com estado antigo; (e) rollback → volta aos 3 jobs e sem índice.

### Comentários:
- `sql/sandbox/for228_validate_local.sh`: 22 checagens verdes (estado antigo reproduzido com o erro de produção, duplicata aborta sem efeito, aplicação, refresh concorrente, teste com succeeded/failed simulados, idempotência, rollback e reaplicação).

## FASE 3 [Em Progresso ⏰]

Garantias, pre-PR e PR.

### Garantias [Completada ✅]

- code-reviewer: 1 MEDIUM corrigido — o teste acusaria a falha diária antiga do jobid 8 (mesmo comando, às 12:00 UTC) antes do 1º tick novo; agora só conta execuções nos minutos 07/37. 1 LOW corrigido — pré-checagem de `username` dos jobs (pg_cron casa por jobname+username; em produção os 3 são `postgres`). Sandbox ganhou os dois casos (27 checagens verdes).
- Verificação adversarial: o teste pós-aplicação rodado em produção ANTES da migration (só leitura) → `4 falha(s), 2 ok`, exatamente o estado antigo, e "ainda não rodou" (falhas antigas das 12:00 ignoradas).
- `fleet-gate.sh`: sem gate configurado no cortex-v1 (o validador local é o gate).

`fleet-gate.sh`, `code-reviewer`, `adr-compliance-checker` STRICT; verificação adversarial do lead (rodar o sandbox,
ler o diff, conferir os comandos reais de produção contra o SQL).

### Pre-PR [Completada ✅]

- master-docs-checker: alinhado (2 BAIXOS: nome do índice mantido = o de 2026-06-29; nota de 1c adicionada em critical-rules).
- test-planner: 5 casos acrescentados (startup timeout sem start_time, execução escorregada, índice errado de mesmo nome, job desativado religado via `cron.alter_job`, contagem só de jobs de refresh). Sandbox: 35 checagens verdes.
- code-reviewer final: sem achados bloqueantes.
- Verificação em produção (só leitura): teste acusa exatamente o estado antigo; regex acha só os jobs 6/7/8; 148 execuções antigas (minuto 0) ignoradas.

### PR [Em Progresso ⏰]

PR em cortex-v1 (público: descrição neutra), Deploy Notes com ordem de aplicação e horário. Linear → In Review. Para
no PR (sem `--merge`). Aplicação em produção = humano.
