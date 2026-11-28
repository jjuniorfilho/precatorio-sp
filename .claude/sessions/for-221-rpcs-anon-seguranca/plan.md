# FOR-221 — fechar EXECUTE das funções de `public` + guard por papel

Se você está trabalhando nesta feature, atualize este plan.md conforme progride.
Tudo aqui é ENTREGA DE ARQUIVOS. Nada é aplicado em produção pelo agente (freio 3).

Sequência: Fase 1 → 2 → 3 → 4 (cada uma depende da anterior). Dentro da Fase 1 os 4 arquivos SQL podem ser
escritos em paralelo, mas o `1_revoke_e_guards` define os nomes que os outros usam.

## FASE 1 [Não Iniciada ⏳] — SQL de produção

### `sql/2026-11-28_for221_0_crawler_app_metadata.sql` [Não Iniciada ⏳]
UPDATE em `auth.users` (merge `{"role":"crawler"}` em `raw_app_meta_data`) só para `crawler@forjuris.com.br`
+ SELECT de conferência. Cabeçalho: é o passo 1 do runbook, o humano executa.

### `sql/2026-11-28_for221_1_revoke_e_guards.sql` [Não Iniciada ⏳]
Em uma transação:
1. Cabeçalho: evidência (consultas de inventário), ordem de aplicação, link pro rollback.
2. Helpers `is_admin`, `is_admin_or_crawler`, `is_internal_call`, `assert_admin`, `assert_admin_or_crawler` + grants.
3. Schema `for221_backup` (revoke all de public/anon/authenticated) + tabelas `funcoes` e `default_acl`; snapshot
   `on conflict do nothing`.
4. DO: listas `v_admin` (27), `v_worker` (27), `v_fechadas` (56). Checa drift (toda função postgres de `public`
   fora das listas/helpers → exception; nome listado ausente → exception, exceto `for221.sandbox=on`).
   Injeta guard (plpgsql após 1º `begin`; sql como 1ª instrução), idempotente pelo marcador `FOR-221 guard`.
   Revoga `PUBLIC, anon` de todas; `authenticated` das fechadas; garante `authenticated` nas com guard.
5. Default privileges (global PUBLIC; schema public anon).
6. DO de auto-checagem (anon sem EXECUTE em nada; authenticated só nas 54+2; toda guardada tem marcador) → exception se falhar (rollback da transação).

### `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql` [Não Iniciada ⏳]
Um DO que termina em RAISE EXCEPTION com relatório. Simula anon / admin / crawler / parceiro / service_role / sem JWT
com `set_config('role',…,true)` + `set_config('request.jwt.claims',…,true)`. Chamadas leves: `contar_processos_incidente(p_q=>'00')`
(vira `and false`), `coleta_config_listar()`, `skip_crawler_job(uuid zero)`, `refresh_mv_partes_passivas_mais_comuns` (só EXECUTE check
via `has_function_privilege`, não executa). Linhas ✔/✘ e total de falhas.

### `sql/2026-11-28_for221_9_rollback.sql` [Não Iniciada ⏳]
Recria cada função do backup (`execute def`), restaura ACL via `aclexplode`, devolve default privileges,
remove `assert_*`/`is_internal_call` e (se sem dependentes) `is_admin*`. Mantém o schema de backup.

## FASE 2 [Não Iniciada ⏳] — Sandbox

### `sql/sandbox/for221_live_defs.sql` [Não Iniciada ⏳]
Definições vivas (prod 2026-11-28) de: `claim_crawler_jobs`, `coleta_config_set_enabled`, `crawler_status_quadro`,
`enfileirar_processos_lead`, `enqueue_crawler_job`, `partes_passivas_mais_comuns`, `recalcula_qtd_partes_ativas`,
`refresh_mv_partes_passivas_mais_comuns`, `trg_leads_enfileira_crawler`, `trg_partes_qtd_ins`, `update_updated_at`,
`_where_processo_incidente(21 args)`, `contar_processos_incidente`. Mais `coleta_config_listar`/`skip_crawler_job` mínimos? — não:
usar só definições vivas; o teste pós-aplicação lida com função ausente ("ausente").

### `sql/sandbox/for221_validate_local.sh` [Não Iniciada ⏳]
PG15 local porta 54361. Papéis + default ACL estilo Supabase + `auth.jwt()` idêntico ao de prod; tabelas stub
(crawler_queue, processos, incidentes, partes, djen_depre, leads com RLS/policy anon, coleta_config, MV); triggers como em prod.
Cenários:
- antes: anon executa `contar_processos_incidente` (reproduz o bug);
- apply (com `for221.sandbox=on`) + 2º apply (idempotência);
- anon: permission denied em guardadas e fechadas;
- admin: grid OK, coleta_config_set_enabled OK; crawler: claim/enqueue/status_quadro OK, grid 42501; parceiro: 42501;
- service_role: enqueue OK; postgres sem JWT: refresh_mv OK, assert passa;
- authenticated: sem EXECUTE em refresh_mv/_where/update_updated_at;
- anon INSERT leads → crawler_queue recebe o job (trigger chain);
- crawler INSERT partes → qtd_partes_ativas recalculada (trigger invoker → função guardada);
- crawler UPDATE processos → updated_at muda (trigger revogado ainda dispara);
- teste pós-aplicação (arquivo 2) roda e relata 0 falhas;
- rollback → ACLs e prosrc idênticos ao snapshot pré-apply; anon volta a executar.

## FASE 3 [Não Iniciada ⏳] — Revisão
- `fleet-gate.sh`; um code-reviewer (1 subagente por vez); corrigir achados; colar saída do sandbox aqui.

## FASE 4 [Não Iniciada ⏳] — Pre-PR e PR
- `/engineer:pre-pr` (branch-* um de cada vez), `/engineer:pr` base `main`, conta gh `jjuniorfilho`.
- Runbook no corpo do PR e em `runbook.md` da sessão.
