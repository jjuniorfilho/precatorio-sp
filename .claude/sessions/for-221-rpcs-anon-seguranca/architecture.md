# Architecture: FOR-221 — fechar `EXECUTE` das funções de `public` + guard por papel

## 1. Visão de alto nível

### Antes
- 110 funções em `public` com dono `postgres` (+ 26 do `pg_trgm`, dono `supabase_admin`).
- 88 executáveis por `anon` (77 `security definer`); nenhuma checa o chamador.
- `pg_default_acl` (role `postgres`, schema `public`, funções): `postgres, anon, authenticated, service_role`
  + o default global do Postgres `EXECUTE` para `PUBLIC`. Toda função nova nasce aberta.
- Papéis no JWT (`app_metadata.role`): 3 logins `admin`; `crawler@forjuris.com.br` sem `role`.

### Depois
- `anon`/`PUBLIC`: nenhuma função de `public` com dono `postgres` (helpers novos inclusive).
- `authenticated`: só as 54 funções com guard + `is_admin()`/`is_admin_or_crawler()` (para a FOR-222 usar em RLS).
- `service_role`: inalterado (todas).
- Funções novas criadas pelo `postgres`: nascem sem `PUBLIC`/`anon` (mantêm `authenticated`/`service_role` —
  a FOR-222 já prevê guard em toda RPC nova).

```mermaid
flowchart LR
  subgraph Clientes
    A[anon - site público]
    AD[authenticated role=admin - /admin]
    CR[authenticated role=crawler - workers]
    SR[service_role - edge/server functions]
    PC[postgres sem JWT - pg_cron / SQL Editor]
  end
  subgraph public
    G1["27 RPCs admin<br/>(assert_admin)"]
    G2["27 RPCs fila/worker<br/>(assert_admin_or_crawler)"]
    C["56 fechadas<br/>(cron, triggers, internas, diag_*)"]
    T["trigger leads → enfileirar_processos_lead → enqueue_crawler_job"]
  end
  A -- "EXECUTE revogado" --x G1
  A -- "INSERT leads (policy)" --> T
  T -- "pg_trigger_depth()>0 → interno" --> G2
  AD --> G1 & G2
  CR --> G2
  CR -- "42501" --x G1
  SR --> G1 & G2 & C
  PC --> C & G2
```

## 2. Helpers (novos)

| Função | Corpo | EXECUTE |
|---|---|---|
| `is_admin()` | `auth.jwt()->>'role' = 'service_role'` **ou** `auth.jwt()->'app_metadata'->>'role' = 'admin'` | authenticated, service_role |
| `is_admin_or_crawler()` | `is_admin()` **ou** `app_metadata.role = 'crawler'` | authenticated, service_role |
| `is_internal_call()` | `auth.jwt() is null` (sem request do PostgREST: pg_cron, SQL Editor, conexão direta) **ou** `pg_trigger_depth() > 0` (dentro de trigger) | service_role |
| `assert_admin()` | `if not (is_admin() or is_internal_call()) then raise exception 'forbidden' using errcode='42501'` | service_role |
| `assert_admin_or_crawler()` | idem com `is_admin_or_crawler()` | service_role |

Todas `stable`, `security definer`, `set search_path = public`. As `assert_*` são chamadas de dentro de funções
`security definer` (executam como `postgres`), então não precisam de grant para `authenticated`.

**Por que `service_role` conta como admin:** as edge functions (`buscar-precatorio`, `ingest-djen`) e as server
functions (`consulta-oab`, `lead-avulso`) chamam `enqueue_crawler_job` com `service_role`. `service_role` já tem
`BYPASSRLS`, então incluir no `is_admin()` não amplia nada.

**Por que `is_internal_call()`:** o guard é de *ponto de entrada*. Cadeias internas legítimas:
- `anon` INSERT `leads` → `trg_leads_enfileira_crawler` → `enfileirar_processos_lead` → `enqueue_crawler_job`
  (o trigger engole erro com `RAISE WARNING`; sem o bypass o lead público pararia de enfileirar em silêncio);
- `authenticated` (worker) INSERT/UPDATE/DELETE `partes` → `trg_partes_qtd_*` (INVOKER) → `recalcula_qtd_partes_ativas`;
- pg_cron (`postgres`, sem JWT) → `backfill_numero_depre_tick` → `classify_incidentes`; `enfileira_*_tick` →
  `enqueue_crawler_job_forcado`; manual `classify_all` → `classify_processo`.
Pelo PostgREST `request.jwt.claims` está sempre presente (anon inclusive), e `pg_trigger_depth()` é 0 numa
chamada RPC direta. Um trigger só passa argumentos que o nosso próprio código monta.

`is_internal_call()` **não** entra em `is_admin()`: a FOR-222 vai usar `is_admin()` em RLS, e uma policy avaliada
dentro de trigger não pode virar "admin".

## 3. Mecanismo do guard (injeção a partir da definição viva)

Para cada função da lista de guard, no momento do apply:
1. `v_src := prosrc`; se já contém `FOR-221 guard`, pula (idempotente).
2. plpgsql: insere `perform public.assert_X(); /* FOR-221 guard */` logo após o primeiro `begin` do corpo
   (conferido em prod: nas 25 plpgsql o texto antes do 1º `begin` é só `declare …`).
   sql: insere `select public.assert_X(); /* FOR-221 guard */` como **primeira instrução** do corpo.
3. `v_def := pg_get_functiondef(oid)`; troca a ocorrência única de `prosrc` por `v_new_src` (`overlay`);
   `execute v_def`. `CREATE OR REPLACE` mantém dono, ACL, `SET search_path`, `SET statement_timeout`, volatilidade.
4. Backup (`for221_backup.funcoes`: assinatura, def, acl) **antes** de qualquer mudança, `on conflict do nothing`
   (re-execução não sobrescreve o original).

**Plano das RPCs:** plpgsql (`buscar/contar_processos_incidente`) — só um `perform` antes do SQL dinâmico, que
fica intacto. sql — funções `security definer` nunca são inlinadas (memória "SECURITY DEFINER bloqueia
inlining"), e em PG17 cada instrução de função sql não-inlinada é planejada por chamada; a instrução extra não
muda o plano da principal. Converter para plpgsql traria o cache de plano genérico (após 5 execuções), que é
o risco real para `buscar_processos*` com filtros opcionais — por isso **não** converti.

## 4. Inventário e classificação (prod, 2026-11-28)

Fonte crua: `inventario-prod-2026-11-28.txt` (flags P/A/U = EXECUTE para PUBLIC/anon/authenticated).

### 4.1 Guard `assert_admin()` — 27 (chamadas pelo /admin; `authenticated` mantém EXECUTE)
sql (20): `buscar_advogado_detalhe`, `buscar_advogados`, `buscar_campos_grid_processo`, `buscar_processo_detalhe`,
`buscar_processos`, `buscar_processos_agrupado`, `coleta_config_listar`, `coleta_runs_recentes`,
`coleta_runs_ultima_por_padrao`, `crawler_execucoes_por_hora`, `crawler_execucoes_recentes`,
`crawler_fila_pendente_tendencia`, `crawler_queue_erro_categoria_counts`, `crawler_queue_status_counts`,
`crawler_ritmo_processamento`, `djen_dias_recentes`, `erros_por_categoria_24h`, `pagamentos_consultas_recentes`,
`partes_passivas_buscar`, `partes_passivas_mais_comuns`.
plpgsql (7): `buscar_processos_incidente`, `contar_processos_incidente`, `coleta_config_set_enabled`,
`listar_consultas_pagamento`, `pagamentos_consultas_resumo`, `requeue_failed`, `set_parceria_status`.
Chamador: `frontend/src/lib/api/{processos,coleta,coleta-graficos,advogados}.ts` (client do browser logado),
importados só por `src/routes/admin.*` e por `consultas-tjsp-log`, `ente-devedor-combobox`,
`novo-lead-avulso-dialog` (usados só em rotas admin).

### 4.2 Guard `assert_admin_or_crawler()` — 27
sql (9): `backfill_oficio_incidentes_lote_worker` (backfill-oficio.ts), `buscar_incidentes_processo`
(admin + reclassify-oc.ts), `crawler_status_quadro` (scripts/status-quadro.mjs), `listar_incidentes_para_refresh`,
`listar_processos_para_reclassificar`, `marcar_pagamentos_consultado`, `priorizar_jobs_manual`,
`recalcula_qtd_partes_ativas` (trigger invoker `trg_partes_qtd_*`), `skip_crawler_job`.
plpgsql (18): `claim_crawler_jobs`, `complete_crawler_job`, `fail_crawler_job`, `classify_incidentes`,
`classify_processo`, `enqueue_crawler_job` (+ edge functions service_role + trigger de leads),
`enqueue_crawler_job_forcado`, `merge_legado_cumprimento_para_principal`, `merge_legado_incidente`,
`merge_legado_processo`, `merge_legado_processo_para_cumprimento`, `precatorios_delete_fonte`,
`precatorios_insert_lote` (import-depre-pdf.ts), `registrar_consulta_pagamento`,
`registrar_progresso_consulta_pagamento`, `reset_orfaos_crawler_queue`, `upsert_precatorios_pagamentos`,
`vincular_numero_depre_reverso`.

### 4.3 Fechadas (revoke `PUBLIC`, `anon`, `authenticated`; ficam `postgres` + `service_role`) — 56
- **pg_cron (postgres)** — 9 (+1 já fechada = 10): `enqueue_stale_processos`, `refresh_mv_advogados`, `refresh_mv_advogado_carteira`,
  `refresh_mv_resumo_descobertas`, `refresh_mv_processos_agrupado`, `refresh_mv_partes_passivas_mais_comuns`,
  `backfill_numero_depre_tick`, `enfileira_sem_titular_tick`, `reprocessa_incidentes_sem_andamentos_tick`
  (+ `for202_backfill_cessao_credito_tick`, já fechada). *(9 funções em 10 jobs; o job 7 é `refresh materialized view` direto.)*
- **triggers** — 14 (1 já fechada): `update_updated_at`, `sync_em_cumprimento_real`, `sync_em_cumprimento_on_cumprimento_change`,
  `tg_crawler_queue_segredo_justica`, `trg_andamentos_oficio_ins/del`, `trg_djen_depre_valor_para_incidentes`,
  `trg_incidentes_segredo_justica`, `trg_incidentes_valor_depre`, `trg_partes_qtd_ins/del/upd`,
  `trg_processos_segredo_justica_marca`, `trg_leads_enfileira_crawler` (já fechada). Trigger não exige EXECUTE
  de quem dispara (o privilégio é checado no `CREATE TRIGGER`) — provado no sandbox.
- **internas** (só chamadas por outras funções): `_where_processo_incidente` ×3, `recalcula_oficio_incidentes`
  (chamada por `trg_andamentos_oficio_*`/`backfill_oficio_incidentes_lote`, todas definer/postgres),
  `enfileirar_processos_lead`, `backfill_oficio_incidentes_lote/loop`, `backfill_qtd_partes_ativas_lote/loop/tick`,
  `obter_progresso_consulta_pagamento` (service_role) — as 7 últimas já estavam fechadas.
- **manuais / sem chamador em código** — `diag_*` (12), `classify_all`, `calcular_oc`, `lookup_precatorios_lote`,
  `precatorios_baixar_ausentes`, `precatorios_insert_baixados`, `priorizar_fila_0500`, `resumo_descobertas`
  (o front lê `mv_resumo_descobertas` direto), `backfill_valor_depre_tick`, `enfileira_depre_sem_ficha_tick` — 21.
- **internas** somam 11 (7 já fechadas). Total: 10 + 14 + 11 + 21 = 56.

Verificação de dependências (`pg_depend`): nenhuma view, policy, default ou índice referencia função de `public`;
só triggers. Logo, revogar `authenticated` de funções internas não quebra leitura de view/policy.

### 4.4 Fora do escopo
- 26 funções do `pg_trgm` (dono `supabase_admin`): funções C puras de extensão (similarity etc.). Não alteradas;
  `ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin` exigiria ser `supabase_admin`.
- `storage`/`graphql*` schemas: não tocados.

## 5. Default privileges

```sql
alter default privileges for role postgres revoke execute on functions from public;              -- global
alter default privileges for role postgres in schema public revoke execute on functions from anon;
```
O `PUBLIC` vem do default **global** do Postgres, não da entrada do schema; por isso a 1ª instrução é sem
`in schema`. Dono confirmado: todas as 110 são do `postgres`, e o editor/migrations do Lovable rodam como `postgres`.

## 6. Arquivos

- `sql/2026-11-28_for221_0_crawler_app_metadata.sql` — passo 1 do runbook (humano), UPDATE em `auth.users` + conferência.
- `sql/2026-11-28_for221_1_revoke_e_guards.sql` — helpers, backup, guards, revokes, default privileges, auto-checagem.
- `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql` — DO que termina em `RAISE EXCEPTION` com o relatório.
- `sql/2026-11-28_for221_9_rollback.sql` — restaura definições + ACLs do backup, default privileges, remove helpers.
- `sql/sandbox/for221_live_defs.sql` — definições vivas (prod, 2026-11-28) do subconjunto usado no sandbox.
- `sql/sandbox/for221_validate_local.sh` — Postgres 15 local descartável, porta 54361.

## 7. Trade-offs e alternativas

| Alternativa | Por que não |
|---|---|
| Copiar no arquivo o `CREATE OR REPLACE` de cada uma das 54 funções | ~100 KB de SQL; risco de divergir da versão viva entre o diagnóstico e o apply (o Lovable pode alterar funções). A injeção lê a definição no momento do apply e o backup guarda a original exata. |
| Converter as sql para plpgsql | Cache de plano genérico pode piorar `buscar_processos*`; mais diff. |
| Só revogar `anon` (sem guard) | A FOR-220 cria `parceiro` como `authenticated`; sem guard ele chamaria tudo. |
| `revoke authenticated` + wrapper | Duplicaria as 54 assinaturas e mudaria nomes chamados pelo front/worker. |

## 8. Consequências adversas / riscos

- **Ordem do runbook:** se o SQL for aplicado antes de os workers terem `role=crawler` no token, toda chamada
  de fila retorna `42501` (workers param de processar; nada é corrompido). Mitigação: passo 1 e 2 antes; rollback pronto.
- VPS: o README diz que a VPS pode usar `SUPABASE_SERVICE_ROLE_KEY` — nesse caso não é afetada (`is_admin()` cobre
  `service_role`). Não consegui verificar o `.env` da VPS.
- Telas do /admin com login sem `role=admin` (não existe hoje) passam a receber `forbidden`.
- `backfill-oficio.ts` e `status-quadro.mjs` usam o login do `.env.mac` (`crawler@`) → cobertos pelo `admin_or_crawler`.
- Tabelas com policy `TO authenticated USING (true)` (processos, incidentes, partes, andamentos, cumprimentos,
  djen_depre) seguem legíveis por qualquer login — fora do escopo, mas **bloqueador para a FOR-220** (parceiro).

## 8b. Decisões pós-revisão (code-reviewer)
- **Funções novas continuam executáveis por `authenticated` por default** (só `PUBLIC`/`anon` saem). Revogar também
  `authenticated` no default faria toda RPC nova do Lovable falhar no /admin até alguém lembrar do grant; a FOR-220
  já prevê guard em toda RPC nova. Compensação: regra 1b em `critical-rules.md` + varredura do guard no teste pós-aplicação.
- **Guard só existe no catálogo vivo:** os arquivos antigos de `sql/` das 54 funções não têm a linha. Redeploy a partir
  deles remove o guard em silêncio (o grant de `authenticated` fica). Mitigação: regra 1b + o teste pós-aplicação varre
  todas as 54 (login sem papel → `forbidden`) e acusa guard ausente. Atualizar os arquivos-fonte fica como follow-up.
- Default global (`revoke execute on functions from public` para o role `postgres`) vale para **todos os schemas**,
  inclusive objetos de extensão criados/atualizados pelo `postgres` depois. Registrado no runbook.
- Pré-checagens adicionadas ao apply: aborta se função a fechar for usada por view/MV/policy/default/check/índice
  (EXECUTE seria checado contra quem consulta). Prod 2026-11-28: nenhuma (pg_depend só triggers; nenhuma policy chama função de public).
- Rollback: não sobrescreve função alterada depois da FOR-221 (só tira o guard); backup mais antigo por assinatura;
  helpers mantidos se outra função ainda os usa.

## 9. Premissas
- `request.jwt.claims` sempre presente em chamadas via PostgREST (anon inclusive) — padrão do Supabase.
- `crawler@` é o único login não-admin hoje (consulta em `auth.users`: 4 logins, 3 `admin`).

---

## ✅ Verificação de Consistência

**Data**: 2026-11-28
**Status**: ⚠️ CORRIGIDO

### Checklist
- [x] context.md e architecture.md consistentes (problema, contagens 27/27/56, estratégia de injeção, arquivos)
- [x] Conforme especificação da issue (helpers com nomes exatos; revoke PUBLIC/anon; default privileges; guard 42501; triggers/cron revogados; sem piorar a grid; rollback; validação local)
- [x] Conforme padrões do projeto (SQL em `sql/AAAA-MM-DD_forNNN_*.sql`; sandbox `sql/sandbox/forNNN_validate_local.sh`; teste do SQL Editor em 1 DO com RAISE EXCEPTION)
- [x] Regra crítica 1 (CPF) — é exatamente o que esta issue fecha

### Correções Aplicadas
- context.md: contagem de funções executáveis por anon corrigida de 84 para 88 (77 definer) após recontar o inventário salvo.
- Classificação: `buscar_incidentes_processo` saiu de "admin" para "admin|crawler" (reclassify-oc.ts usa); `recalcula_qtd_partes_ativas`
  mantém `authenticated` (trigger invoker) com guard; `recalcula_oficio_incidentes` perde `authenticated` (só chamadores definer).

### Notas
- Desvio consciente da sugestão da issue ("converter para plpgsql ou wrapper"): guard como 1ª instrução da função sql. Mesma semântica, sem efeito no plano.
- `is_admin()` inclui `service_role` — documentar na FOR-222.
