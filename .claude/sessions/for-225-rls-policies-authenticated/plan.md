# FOR-225 — Policies RLS só para admin/crawler

Se você está trabalhando nesta feature, certifique-se de atualizar este arquivo plan.md conforme progride.

Sequência: FASE 1 → 2 → 3 → 4 (cada fase depende da anterior; nada em paralelo — cap de 1 subagente).

## FASE 1 — SQL principal [Completada ✅]

### `sql/2026-11-28_for225_rls_admin_ou_crawler.sql` [Completada ✅]

- Cabeçalho: evidência (pg_policies 2026-11-28), inventário, ordem de aplicação, ROLLBACK exato entre
  `-- ROLLBACK-BEGIN` / `-- ROLLBACK-END` (o sandbox extrai e executa esse bloco).
- Transação; `set local role postgres`, `lock_timeout 15s`, `statement_timeout 60s`.
- DO de pré-requisito: aborta com mensagem clara se `is_admin_or_crawler()` não existir OU se `authenticated` não
  tiver EXECUTE nela (senão a policy negaria até admin/crawler).
- 13× drop antiga + drop/create `<tabela>_admin_ou_crawler` `FOR ALL TO authenticated USING/WITH CHECK
  ((select public.is_admin_or_crawler()))`.
- Auto-checagem: 1 policy por tabela, a nova; RLS ligado; nenhuma policy `true` para authenticated/public em `public`.

## FASE 2 — Sandbox local [Completada ✅]

### `sql/sandbox/for225_validate_local.sh` (porta 54363) [Completada ✅]

Saída (2026-11-28, postgres@15, 109 checagens ✔, exit 0) — resumida (a matriz 13 tabelas × 6 papéis foi colapsada):

```
✔ antes: 13 policies abertas (como prod) (13)
✔ antes: parceiro lê/escreve processos (o furo) (S=2 I=ok U=2 D=2)
✔ sem helper: aborta com mensagem clara
✔ sem helper: catálogo de policies intacto (t)
✔ sem EXECUTE: aborta com mensagem clara
✔ sem EXECUTE: catálogo de policies intacto (t)
✔ aplicado: 13 policies *_admin_ou_crawler (13)
✔ aplicado: nenhuma policy true p/ authenticated (0)
✔ policies fora do escopo intocadas (2)
✔ <13 tabelas> admin|crawler|service_role      (S=2 I=ok U=2 D=2)          ← 39 linhas
✔ <13 tabelas> parceiro|login sem papel|anon   (S=0 I=negado U=0 D=0)      ← 39 linhas
✔ authenticated sem claims (S=0 I=negado U=0 D=0)
✔ controle: leads admin-only continua igual (S=0 I=negado U=0 D=0)
✔ plano usa InitPlan para is_admin_or_crawler()
✔ teste pós-aplicação: 0 falha(s)
   FOR-225 TESTE: 0 falha(s), 84 ok
   admin/crawler/service_role: escrita coleta_runs insert=ok update=1 delete=1
   parceiro/login sem papel/anon: escrita coleta_runs insert=negado update=0 delete=0
✔ teste pós-aplicação não deixou escrita (0)
✔ teste pós-aplicação não apagou linha real (2)
✔ reaplicar: mesmo catálogo (idempotente) (t)
✔ rollback: policies idênticas às de antes (t)
✔ backup: 13 policies de antes (reaplicar não duplicou) (13)
✔ rollback do cabeçalho = backup gravado pelo apply (0)
✔ backup inacessível para anon/authenticated (f)
✔ rollback: comportamento antigo de volta (S=2 I=ok U=2 D=2)
✔ teste pós-aplicação acusa as policies antigas (28 falha(s))
✔ rollback reexecutado: idempotente (t)
✔ reaplicar após rollback: mesmo estado (t)
✔ FOR-225 sandbox: tudo OK
```

## FASE 3 — Teste pós-aplicação [Completada ✅]

### `sql/2026-11-28_for225_teste_pos_aplicacao.sql` [Completada ✅]

- Um DO; papéis admin, crawler, service_role, parceiro, login sem papel, anon (set_config role + claims).
- Leitura: `select 1 from <t> limit 1` nas 13 tabelas; esperado = linha de base do postgres (quem pode) ou 0.
- Escrita só em `coleta_runs`: quem pode insere/altera/apaga a PRÓPRIA linha de teste (sub-bloco desfeito);
  quem não pode: INSERT 42501, UPDATE/DELETE numa linha real → 0 linhas (invisível, nada travado).
- Termina em RAISE EXCEPTION com relatório; `statement_timeout 30s`, `lock_timeout 2s`.

## FASE 4 — Docs e fechamento [Completada ✅]

### `critical-rules.md` +1 linha na seção 1 [Completada ✅]
Linha inserida após "SEMPRE usar RLS"; `git merge-tree` com `origin/fleet/for-221-rpcs-anon-seguranca` (PR #60): sem conflito.

### fleet-gate + code-reviewer [Completada ✅]
- fleet-gate: nenhum gate configurado (repo SQL/worker) — ok.
- code-reviewer: sem bloqueante. Aplicado:
  1. locks: `lock_timeout` 15s → 3s + `LOCK TABLE` único das 13 tabelas (pega tudo ou falha rápido, sem segurar
     meio conjunto nem fila longa travando leitores); runbook: pausar worker/cron e conferir pg_stat_activity.
  2. backup `for225_backup.policies` (1ª execução) das policies atuais → rollback conferível contra prod.
  3. teste pós-aplicação: 42501 por falta de GRANT conta como "não vê"/"negado"; UPDATE/DELETE envoltos.
  4. linha real do teste: `status <> 'running'`.
  5. tabelas vazias reportadas como "não testado".
  6. comentário: auto-checagem final varre TODO o public de propósito.
  Não aplicado: sandbox sem triggers reais/concorrência (coberto pelo teste pós-aplicação em prod).

### Comentários
- Usei `(select fn())` e não a chamada nua: `is_admin_or_crawler` é sql security definer (nunca inlinada); sem o
  sub-select seria avaliada por linha em incidentes/andamentos. Confirmado InitPlan no EXPLAIN do sandbox.
- UPDATE/DELETE de parceiro não dão erro, dão 0 linhas (é assim que USING falso responde no Postgres). INSERT dá 42501.
- Achados FORA do escopo (não corrigidos; ver context.md): `precatorios_bkp_fonte_null_20261108` com CPF/CNPJ,
  RLS desligado e SELECT para anon; MVs `mv_processos_agrupado`/`mv_advogado_carteira`/`mv_resumo_descobertas`
  com SELECT para anon/authenticated (MV não tem RLS).

## FASE 5 — Pre-PR [Completada ✅]

- branch-master-docs-checker: atualizados `backend-conventions.md` (RLS das 13 tabelas + nota de que `precatorios`
  hoje é admin-only) e `frontend-lovable.md` (checklist de RLS). **Pendente de propósito (conflito com PR #60):**
  `critical-rules.md:14` ("precatorios é pública") e o exemplo `admin_read_funnel ... USING (true)` em
  `backend-conventions.md` (~l.168), que estão dentro/colados nos hunks da FOR-221. Corrigir depois do merge do #60.
- test-planner-branch: sandbox agora cobre upsert (crawler ok / parceiro negado), cadeia de trigger invoker
  partes→incidentes como crawler, e o ramo "linha real" do teste pós-aplicação (antes ficava vazio porque todas as
  linhas eram 'running'). Teste pós-aplicação ganhou informativos: logins por `app_metadata.role` e funções invoker
  executáveis por authenticated que citam as tabelas. Sandbox final: 114 ✔, exit 0.
- Sem teste node de texto do SQL (o sandbox executa o arquivo real).
