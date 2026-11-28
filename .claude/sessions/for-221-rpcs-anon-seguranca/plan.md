# FOR-221 — fechar EXECUTE das funções de `public` + guard por papel

Se você está trabalhando nesta feature, atualize este plan.md conforme progride.
Tudo aqui é ENTREGA DE ARQUIVOS. Nada é aplicado em produção pelo agente (freio 3).

Sequência: Fase 1 → 2 → 3 → 4 (cada uma depende da anterior). Dentro da Fase 1 os 4 arquivos SQL podem ser
escritos em paralelo, mas o `1_revoke_e_guards` define os nomes que os outros usam.

## FASE 1 [Completada ✅] — SQL de produção

### `sql/2026-11-28_for221_0_crawler_app_metadata.sql` [Completada ✅]
UPDATE em `auth.users` (merge `{"role":"crawler"}` em `raw_app_meta_data`) só para `crawler@forjuris.com.br`
+ SELECT de conferência. Cabeçalho: é o passo 1 do runbook, o humano executa.

### `sql/2026-11-28_for221_1_revoke_e_guards.sql` [Completada ✅]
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

### `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql` [Completada ✅]
Um DO que termina em RAISE EXCEPTION com relatório. Simula anon / admin / crawler / parceiro / service_role / sem JWT
com `set_config('role',…,true)` + `set_config('request.jwt.claims',…,true)`. Chamadas leves: `contar_processos_incidente(p_q=>'00')`
(vira `and false`), `coleta_config_listar()`, `skip_crawler_job(uuid zero)`, `refresh_mv_partes_passivas_mais_comuns` (só EXECUTE check
via `has_function_privilege`, não executa). Linhas ✔/✘ e total de falhas.

### `sql/2026-11-28_for221_9_rollback.sql` [Completada ✅]
Recria cada função do backup (`execute def`), restaura ACL via `aclexplode`, devolve default privileges,
remove `assert_*`/`is_internal_call` e (se sem dependentes) `is_admin*`. Mantém o schema de backup.

## FASE 2 [Completada ✅] — Sandbox

### `sql/sandbox/for221_live_defs.sql` [Completada ✅]
Definições vivas (prod 2026-11-28) de: `claim_crawler_jobs`, `coleta_config_set_enabled`, `crawler_status_quadro`,
`enfileirar_processos_lead`, `enqueue_crawler_job`, `partes_passivas_mais_comuns`, `recalcula_qtd_partes_ativas`,
`refresh_mv_partes_passivas_mais_comuns`, `trg_leads_enfileira_crawler`, `trg_partes_qtd_ins`, `update_updated_at`,
`_where_processo_incidente(21 args)`, `contar_processos_incidente`. Mais `coleta_config_listar`/`skip_crawler_job` mínimos? — não:
usar só definições vivas; o teste pós-aplicação lida com função ausente ("ausente").

### `sql/sandbox/for221_validate_local.sh` [Completada ✅]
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

### Comentários (Fases 1–2):
- Classificação é por NOME: 108 nomes = 110 funções (`_where_processo_incidente` tem 3 overloads) → 27 admin, 27 worker, 54 nomes/56 funções fechadas.
- Marcador do guard virou comentário de BLOCO (`/* FOR-221 guard */`): com `--`, um corpo com código na mesma linha do
  `begin` (ou sql sem quebra inicial) teria o resto da linha comentado. Caso-limite sintético no sandbox prova.
- Sandbox achou: `pgcrypto` em public poluía o inventário (removido; `gen_random_uuid` é nativo).
- Trigger function revogada de `authenticated` continua disparando (privilégio só é checado no CREATE TRIGGER) — provado.
- Pré-checagem SÓ-LEITURA em prod (catálogo, 2026-11-28): as 54 funções com guard existem, 1 overload cada, corpo
  aparece 1 vez em `pg_get_functiondef`, todas as plpgsql têm `begin`, nenhuma já tem guard, só sql/plpgsql.
- Runbook: `runbook.md` desta pasta.

### Saída do sandbox (`sql/sandbox/for221_validate_local.sh`, PG 15 local, 2026-11-28)
```
✔ schema mínimo (papéis/default ACL/auth.jwt idênticos a prod; RLS de processos/incidentes/partes/leads)
✔ definições carregadas (17 vivas + 2 casos-limite sintéticos) (19)
--- antes da FOR-221
✔ BUG reproduzido: anon executa contar_processos_incidente (ok)
✔ BUG reproduzido: anon liga/desliga rotina de coleta (ok)
✔ drift: transação desfeita (nada mudou) (ok)
✔ drift: helpers também desfeitos (0)
✔ drift detectado e abortado: fora da classificação (drift desde 2026-11-28): fn_nao_classificada()
✔ view que usa função a fechar detectada e apply abortado
--- apply
psql:sql/2026-11-28_for221_1_revoke_e_guards.sql:473: NOTICE:  FOR-221: ok — guard em 11 funções, 8 fechadas (prod esperado: 54 e 56)
✔ aplicado 2x sem erro (idempotente)
✔ guard injetado 1 vez só (contar_processos_incidente) (1)
✔ backup guarda a versão SEM guard mesmo após 2º apply (0)
✔ classificação: 108 nomes (110 funções; _where_processo_incidente tem 3 overloads) + 5 helpers (113)
✔ classificação por nome 27/27/54 (admin=27,fechada=54,helper=5,worker=27)
--- corpo após guard (diff em relação à definição viva)

  select public.assert_admin_or_crawler(); /* FOR-221 guard */


declare
  v_where text;
  v_sql text;
  v_count bigint;
begin
  perform public.assert_admin(); /* FOR-221 guard */
  v_where := public._where_processo_incidente(
✔ contar_processos_incidente: única mudança é a linha do guard (SQL dinâmico intacto) (t)
✔ crawler_status_quadro mantém SET search_path/statement_timeout ({search_path=public,statement_timeout=60s})
✔ crawler_status_quadro mantém STABLE SECURITY DEFINER (strue)
--- anon
✔ anon: public.contar_processos_incidente(p_q => '00') (negado)
✔ anon: public.coleta_config_set_enabled('caderno_dje', false) (negado)
✔ anon: public.crawler_status_quadro() (negado)
✔ anon: count(*) from public.claim_crawler_jobs(1) (negado)
✔ anon: public.enqueue_crawler_job('X', 'manual') (negado)
✔ anon: public.refresh_mv_partes_passivas_mais_comuns() (negado)
✔ anon: public._where_processo_incidente(null,null,null,null,null,nu (negado)
✔ anon: public.is_admin() (negado)
✔ anon: public.assert_admin() (negado)
✔ anon: 0 funções de public executáveis (0)
--- admin
✔ admin: grid (contar, p_q curto) (ok)
✔ admin: contar_processos_incidente() = 1 executando como authenticated (ok)
✔ admin: coleta_config_set_enabled (ok)
✔ admin: escrita efetivada (f)
✔ admin: coleta_config_listar (sql) (ok)
✔ admin: partes_passivas_mais_comuns (sql) (ok)
✔ admin: crawler_status_quadro (ok)
✔ admin: refresh_mv (só cron) negado (negado)
✔ admin: casos-limite (código na linha do BEGIN / sql sem quebra) continuam retornando 7 (ok)
✔ crawler: casos-limite barrados pelo guard (forbiddenforbidden)
    | 
    |   select public.assert_admin(); /* FOR-221 guard */
    | select 7
    | BEGIN
    |   perform public.assert_admin(); /* FOR-221 guard */ RETURN 7; END
--- crawler
✔ crawler: claim_crawler_jobs reivindica 1 job (ok)
✔ crawler: skip_crawler_job (sql) (ok)
✔ crawler: skip efetivado (segredo_justica)
✔ crawler: enqueue_crawler_job (ok)
✔ crawler: crawler_status_quadro (status-quadro.mjs) (ok)
✔ crawler: grid contar → 42501 forbidden (forbidden)
✔ crawler: coleta_config_set_enabled → forbidden (forbidden)
✔ crawler: partes_passivas_mais_comuns (sql) → forbidden (forbidden)
✔ crawler: refresh_mv → negado (negado)
--- parceiro e login sem papel
✔ parceiro: grid → forbidden (FOR-220 libera) (forbidden)
✔ parceiro: fila → forbidden (forbidden)
✔ parceiro: recalcula_qtd_partes_ativas direto → forbidden (forbidden)
✔ login sem app_metadata.role → forbidden (forbidden)
--- service_role (edge functions) e postgres sem JWT (pg_cron / SQL Editor)
✔ service_role: enqueue_crawler_job (buscar-precatorio/ingest-djen) (ok)
✔ service_role: grid (ok)
✔ service_role: função fechada (mantém EXECUTE) (ok)
✔ postgres sem JWT (pg_cron): refresh_mv executa (ok)
✔ postgres sem JWT: RPC com guard executa (is_internal_call) (0)
✔ postgres sem JWT: is_internal_call() = true (t)
--- triggers
✔ anon INSERT leads (policy anon_insert_leads) (ok)
✔ lead público → trigger → enfileirar_processos_lead → enqueue_crawler_job (guard deixou passar: pg_trigger_depth) (1)
✔ crawler INSERT partes (ok)
✔ trg_partes_qtd_ins (INVOKER, revogado) → recalcula_qtd_partes_ativas (guard) recalculou (1)
✔ crawler UPDATE partes (trg_partes_qtd_upd + update_updated_at) (ok)
✔ crawler DELETE partes (ok)
✔ trg_partes_qtd_del recalculou (0)
✔ crawler UPDATE processos (ok)
✔ update_updated_at (sem EXECUTE p/ authenticated) ainda dispara
✔ authenticated sem EXECUTE em update_updated_at (f)
✔ authenticated executa só 13 no sandbox (11 com guard presentes + is_admin + is_admin_or_crawler) (13)
✔ função nova: sem anon/PUBLIC; com authenticated e service_role (falsetruetrue)
--- sql/2026-11-28_for221_2_teste_pos_aplicacao.sql
psql:sql/2026-11-28_for221_2_teste_pos_aplicacao.sql:164: ERROR:  FOR-221 TESTE: 0 falha(s), 39 ok

✔  anon                     contar_processos_incidente               negado
·  anon                     buscar_processo_detalhe                  ausente (pulado)
·  anon                     lookup_precatorios_lote                  ausente (pulado)
·  anon                     precatorios_delete_fonte                 ausente (pulado)
✔  anon                     claim_crawler_jobs                       negado
✔  anon                     coleta_config_listar                     negado
✔  anon                     is_admin                                 negado
✔  admin                    contar_processos_incidente               ok
✔  admin                    coleta_config_listar                     ok
✔  admin                    skip_crawler_job                         ok
✔  admin                    refresh_mv_partes_passivas_mais_comuns   negado
✔  admin                    is_admin                                 ok
✔  crawler                  claim_crawler_jobs                       ok
✔  crawler                  skip_crawler_job                         ok
✔  crawler                  contar_processos_incidente               forbidden
✔  crawler                  coleta_config_set_enabled                forbidden
✔  crawler                  coleta_config_listar                     forbidden
✔  parceiro                 contar_processos_incidente               forbidden
✔  parceiro                 skip_crawler_job                         forbidden
✔  login sem papel          contar_processos_incidente               forbidden
✔  service_role             contar_processos_incidente               ok
✔  service_role             coleta_config_listar                     ok
✔  postgres sem JWT (cron)  contar_processos_incidente               ok
✔  postgres sem JWT (cron)  is_internal_call                         ok
·  varredura do guard: 11 funções (admin: sem papel + crawler; worker: sem papel)
✔  catálogo: 0 funções de public (dono postgres) executáveis por anon
·  catálogo: 13 funções executáveis por authenticated (esperado 56 em prod: 54 com guard + is_admin + is_admin_or_crawler)
CONTEXT:  PL/pgSQL function inline_code_block line 140 at RAISE
✔ teste pós-aplicação: 0 falhas
--- rollback
✔ rollback: conferência do arquivo 9 só aponta a função alterada depois da FOR-221 (requeue_failed(text))
✔ rollback: avisou que manteve o hotfix
✔ rollback: hotfix preservado (RETURN 8) (8)
✔ rollback: hotfix sem o guard (0)
✔ rollback: prosrc e ACL idênticos ao pré-apply (todas exceto a do hotfix) (0)
✔ rollback: default privileges como antes (00)
✔ rollback: helpers removidos (0)
✔ rollback: comportamento antigo de volta (anon executa) (ok)
✔ reapply após rollback: anon barrado de novo (negado)
✔ reapply após rollback: guard de volta (forbidden)

TODOS OS CENÁRIOS PASSARAM
```

## FASE 3 [Completada ✅] — Revisão
- `fleet-gate.sh`: nenhum gate configurado no repo (nada a verificar).
- code-reviewer (1 subagente): sem bug de corrupção/bypass. Achados tratados:
  1. (médio) pré-checagem de chamadores não-trigger (view/MV/policy/default/check/índice) → adicionada ao apply + teste no sandbox; prod conferido (nenhum).
  2. (médio) guard some em redeploy a partir dos arquivos antigos → regra 1b em critical-rules.md + varredura de TODAS as funções com guard no teste pós-aplicação. Atualizar os arquivos-fonte: follow-up.
  3. (médio) função nova segue aberta para authenticated por default → decisão registrada (architecture §8b) + regra 1b.
  4. (baixo) rollback sobrescrevia hotfix posterior → agora só tira o guard; cenário no sandbox.
  5. (baixo) rollback derrubava helpers ainda usados → agora mantém e avisa.
  6. (baixo) guard dentro de comentário/string → coberto pela varredura do teste pós-aplicação (detecta, não previne).
  7. (baixo) backup duplicado por assinatura → rollback usa o mais antigo.

## FASE 4 [Em Progresso ⏰] — Pre-PR e PR

### Pre-PR [Completada ✅]
- branch-master-docs-checker: regra 1b exigia SECURITY DEFINER implícito → explicitado (+ alternativa INVOKER com is_admin()); context.md recopiou critical-rules; backend-conventions ganhou seção "Funções/RPCs: grants e guards (FOR-221)" (documentation-writer).
- branch-code-reviewer: não existe neste repo; a revisão foi a do code-reviewer da Fase 3.
- test-planner-branch: (a) checagem de trigger INVOKER chamando função a fechar → adicionada ao apply (prod: nenhuma — sync_em_cumprimento_* não chamam funções; trg_partes_qtd_* chamam recalcula_qtd_partes_ativas, que fica aberta com guard);
  (b) timeouts transacionais no teste pós-aplicação (varredura com corpo real se um guard estiver inefetivo); (c) runbook: conferir que todo login do /admin tem role=admin e todo worker usa crawler@.
  Não feito (registrado como não verificado): rodar a injeção sobre as 54 definições reais no sandbox (só 9 vivas + 2 sintéticas); mitigado pela pré-checagem só-leitura em prod (begin/ocorrência/overload) e pela varredura do teste pós-aplicação.
- `/engineer:pre-pr` (branch-* um de cada vez), `/engineer:pr` base `main`, conta gh `jjuniorfilho`.
- Runbook no corpo do PR e em `runbook.md` da sessão.
