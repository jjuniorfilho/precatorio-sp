# FOR-225 — Policies RLS só para admin/crawler

Se você está trabalhando nesta feature, certifique-se de atualizar este arquivo plan.md conforme progride.

Sequência: FASE 1 → 2 → 3 → 4 (cada fase depende da anterior; nada em paralelo — cap de 1 subagente).

## FASE 1 — SQL principal [Não Iniciada ⏳]

### `sql/2026-11-28_for225_rls_admin_ou_crawler.sql` [Não Iniciada ⏳]

- Cabeçalho: evidência (pg_policies 2026-11-28), inventário resumido, ordem de aplicação (após FOR-221 passo 0 +
  token renovado + FOR-221 passo 2), bloco `-- ROLLBACK-BEGIN` … `-- ROLLBACK-END` com as 13 policies antigas exatas.
- `begin; set local role postgres; set local lock_timeout='15s';`
- `DO` de pré-requisito: `to_regprocedure('public.is_admin_or_crawler()')` não nulo e
  `has_function_privilege('authenticated', ..., 'EXECUTE')`; senão RAISE com "aplique a FOR-221 antes".
- 13× `drop policy if exists <antiga>; drop policy if exists <nova>; create policy <tabela>_admin_ou_crawler ...`.
- `DO` de auto-checagem (13 tabelas × 1 policy nova; nenhuma `qual='true'` p/ authenticated em `public`).
- `commit;`

## FASE 2 — Sandbox local [Não Iniciada ⏳]

### `sql/sandbox/for225_validate_local.sh` (porta 54363) [Não Iniciada ⏳]

- Papéis Supabase (anon, authenticated, service_role BYPASSRLS), `auth.jwt()` idêntico, `sb.try()` (molde FOR-221).
- Cria as 13 tabelas (colunas mínimas, `id` + 1 coluna) com RLS e as policies ATUAIS (catálogo vivo).
- Testa ANTES do apply: abortar sem helper (pré-requisito) → policies intactas.
- Cria `is_admin`/`is_admin_or_crawler` iguais à FOR-221 (+ grants), aplica o SQL.
- Matriz em todas as 13 tabelas: admin/crawler S/I/U/D ok; parceiro e sem papel SELECT 0 e I/U/D negados
  (INSERT = erro 42501 de RLS; UPDATE/DELETE = 0 linhas afetadas, que é como o Postgres responde a USING falso);
  anon negado por grant? (no Supabase anon TEM grant; então SELECT 0 / INSERT 42501); service_role ok.
- Snapshot do catálogo antes; rollback extraído do cabeçalho → snapshot idêntico; reaplicar 2x → mesmo estado.
- Teste pós-aplicação (FASE 3) executado no sandbox: relatório esperado.
- EXPLAIN em incidentes como crawler mostra InitPlan (função avaliada 1x).

## FASE 3 — Teste pós-aplicação [Não Iniciada ⏳]

### `sql/2026-11-28_for225_teste_pos_aplicacao.sql` [Não Iniciada ⏳]

- Um `DO`; por papel (admin, crawler, parceiro, sem papel, anon): `set local role` + `request.jwt.claims` via set_config;
  por tabela: `select count(*) from (select 1 from t limit 1)`; escrita só em tabelas pequenas e via SAVEPOINT
  (bloco BEGIN…EXCEPTION, que é savepoint implícito): `update t set <col>=<col> where false`? — não prova nada.
  Usar INSERT sabidamente inválido não. Decisão: escrita testada com `DELETE ... WHERE ctid = (select ctid ... limit 1)`
  dentro de sub-bloco que SEMPRE termina em RAISE (rollback garantido), medindo `ROW_COUNT`.
  Para parceiro: INSERT em `djen_link_diag`/`coleta_runs` deve dar 42501.
- Termina em `RAISE EXCEPTION` com o relatório (rollback por construção).
- `statement_timeout` local curto.

## FASE 4 — Docs e fechamento [Não Iniciada ⏳]

### `critical-rules.md` +1 linha na seção 1 (sem colidir com o hunk do PR #60) [Não Iniciada ⏳]
### Registrar saída do sandbox aqui [Não Iniciada ⏳]
### fleet-gate + code-reviewer [Não Iniciada ⏳]
