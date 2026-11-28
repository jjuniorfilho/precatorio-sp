# Context: FOR-222 — Carteira: SQL base (tabelas, helpers de papel, RPCs `carteira_*`)

> Issue: https://linear.app/forjuris/issue/FOR-222 · Pai: **FOR-220** (Módulo Carteira) · Depende de: **FOR-221** (`public.is_admin()`)
> Worktree/branch: `.claude/worktrees/for-222-carteira-sql-base` · `fleet/for-222-carteira-sql-base` (base `origin/main`)
> Data: 2026-11-28 · Modo: frota autônoma (para no PR aberto)
> Fonte de verdade: `cortex-v1/.claude/sessions/for-220-modulo-carteira/{context,architecture,plan}.md` (architecture §2–§4, plan fases 1–2)

## ⚠️ Regras Críticas do Projeto (resumo aplicável)

As regras completas estão em `docs/technical-context/briefing/critical-rules.md` e copiadas no context da FOR-220. As que valem aqui:

- **Segurança de dados:** RLS ligado em toda tabela privada; acesso só por RPC `security definer` (memória "Admin anon → RPC"). Nada novo exposto para `anon`.
- **SQL versionado** em `sql/YYYY-MM-DD_forNNN_*.sql`, cabeçalho com porquê + ROLLBACK, transação única.
- **Validar SQL EXECUTANDO** num Postgres descartável antes de entregar (memória "Postgres sandbox local"; molde `sql/sandbox/for202_rpcs_validate_local.sh` + `for173_sandbox_schema.sql`).
- **O humano aplica** todo SQL no SQL Editor. Agente não escreve em produção; MCP do Lovable só para metadados.
- **Corrida em escrita concorrente:** contar e inserir sob lock (memória "Corrida em backfill tick").

## Motivação (contexto)

A FOR-220 cria carteiras privadas de processos/incidentes por usuário e o papel `parceiro`. Esta issue é a base de banco dela: as tabelas, os helpers de papel e as 9 RPCs de CRUD. A grid com `p_carteira_id`, os `partes_passivas_*` e os merges de legado são a fase 3 (outra issue, depois da FOR-221). O frontend vem nas fases 4–8.

## Meta

1. `sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql`: `carteiras`, `carteira_itens`, `usuarios_limites` (architecture §2, literal), RLS sem policy, `revoke all` de `anon`/`authenticated`, `is_parceiro()` e `is_admin_or_parceiro()`. Falha cedo, com mensagem clara, se `public.is_admin()` (FOR-221) não existir.
2. `sql/2026-11-28_for220_2_carteiras_rpcs.sql`: as 9 RPCs (§4) em plpgsql `security definer`, com guard de papel, dono-ou-admin, limites do dono, lote inteiro rejeitado, lock advisory por dono e erros de negócio tipados (`forbidden`/42501, `limite_itens`, `limite_carteiras`, `nome_duplicado`).
3. `sql/sandbox/for220_validate_local.sh`: Postgres local descartável (porta 54362) com schema mínimo, stub fiel do `is_admin()` da FOR-221 e todos os cenários das fases 1 e 2 do plan da FOR-220, incluindo concorrência real entre duas sessões.
4. PR no cortex-v1 (base `main`), sem aplicar nada.

## Estratégia

- Reusar as decisões da FOR-220 sem reabrir. Esta sessão detalha só o que a arquitetura deixou implícito: assinaturas e tipos de retorno, comportamento com id inexistente, como saber se o dono é admin, ordem de lock no mover entre donos.
- Sandbox replica os privilégios padrão do Supabase (objetos novos nascem com ALL para `anon`/`authenticated`/`service_role`), para provar que os `revoke` explícitos funcionam.

## Fatos conferidos no banco vivo (só metadados, 2026-11-28)

- `processos.id` e `incidentes.id` são `uuid`; `incidentes.processo_id` é `uuid not null`.
- CNJ: `processos.cnj`, `incidentes.cnj` (nullable) e `incidentes.numero_incidente`.
- Não existe nenhuma tabela/função `carteira*`, `usuarios_limites`, `is_parceiro*` nem `is_admin*` (a FOR-221 ainda não foi aplicada).
- Definição de `is_admin()` na worktree da FOR-221 (`for221_1_revoke_e_guards.sql`): `app_metadata.role='admin'` **ou** `jwt.role='service_role'`. O stub do sandbox copia essa definição.

## Dependências e limitações

- **FOR-221 antes**: o SQL 1 aborta se `public.is_admin()` não existir. A ordem de aplicação é FOR-221 → SQL 1 → SQL 2.
- `service_role` conta como admin (pela FOR-221) mas não tem `auth.uid()`. As RPCs que criam carteira exigem dono explícito nesse caso.
- Não mexe em nenhuma função existente (`buscar_processos_incidente`, `contar_processos_incidente`, `partes_passivas_*`, `merge_legado_*`): é a fase 3.

## Validação

`sql/sandbox/for220_validate_local.sh` termina com "TODOS OS CENÁRIOS OK"; a saída fica registrada no `plan.md`. Produção não é tocada.
