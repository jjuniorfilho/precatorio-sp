# Context: FOR-225 — Policies RLS `TO authenticated USING (true)` → `is_admin_or_crawler()`

> Modo frota AUTÔNOMO (lead = orquestrador). Sem gates humanos, exceto nos freios (produto · arquitetura nova · irreversível/produção).

## ⚠️ Regras Críticas do Projeto (Project Briefing)

Ver `docs/technical-context/briefing/critical-rules.md` (copiado em essência):

- **NUNCA** expor CPF completo fora do admin autenticado; **NUNCA** expor dados de um lead a outro usuário.
- **SEMPRE** usar RLS no Supabase para proteger tabelas.
- `leads`, `tokens`, `funnel_events` privadas (só admin; anon só INSERT em `leads`/`funnel_events`).
- Busca tolerante a formato; valores em centavos; lead em 2 canais (exceção: avulso).
- (FOR-221, ainda não mergeada — PR #60) regra 1b: RPC nova precisa de guard `assert_admin()`/`assert_admin_or_crawler()`; papéis vêm de `app_metadata.role` (`admin`, `crawler`; `service_role` conta como admin).

Padrões de memória aplicáveis:
- SQL é aplicado pelo HUMANO no SQL Editor (só o último resultado aparece) → teste com escrita = 1 `DO` terminando em `RAISE EXCEPTION`.
- Validar SQL EXECUTANDO num Postgres descartável local (`postgresql@15`, molde `sql/sandbox/*_validate_local.sh`).
- MCP do Lovable: timeout não cancela query → só catálogo, consultas leves.

## Problema (motivação)

13 tabelas de `public` têm policy `FOR ALL TO authenticated USING (true)`: qualquer login lê/insere/altera/apaga
direto pela REST. Hoje só existem logins admin e crawler, então não é explorável. A FOR-220 cria o perfil
**parceiro** (externo). **Decisão do humano (2026-11-28): parceiro não edita nem apaga processos; parceiro só lê
por RPC (grid/carteira).**

## Meta

Toda policy aberta dessas 13 tabelas passa a exigir `public.is_admin_or_crawler()` (USING e WITH CHECK).
Admin, crawler e service_role continuam como hoje. Parceiro / login sem papel → 0 linhas no SELECT e erro em
INSERT/UPDATE/DELETE. Anon continua barrado (não há policy para anon nessas tabelas).

## Estado atual (catálogo vivo, 2026-11-28, só metadados)

| tabela | policy atual | qual | with_check |
|---|---|---|---|
| andamentos | admin_all_andamentos | true | true |
| classificacao_regras | admin_all_classificacao_regras | true | (null) |
| coleta_config | admin_all_coleta_config | true | (null) |
| coleta_runs | coleta_runs_authenticated_all | true | true |
| cumprimentos | admin_all_cumprimentos | true | true |
| djen_advogados | djen_advogados_authenticated_all | true | true |
| djen_depre | djen_depre_authenticated_all | true | true |
| djen_dias | djen_dias_authenticated_all | true | true |
| djen_link_diag | djen_link_diag_authenticated_all | true | true |
| eproc_pendentes | eproc_pendentes_authenticated_all | true | true |
| incidentes | admin_all_incidentes | true | true |
| partes | admin_all_partes | true | true |
| processos | admin_all_processos | true | true |

Todas: `PERMISSIVE`, `FOR ALL`, `TO authenticated`, RLS ligado, sem FORCE, dono `postgres` (`rolbypassrls = true`
→ RPCs `security definer` continuam enxergando tudo). Nenhuma policy de `public` tem `roles` contendo `public`.
Nenhuma outra policy de `public` é `true` para authenticated (as demais já exigem `role = 'admin'`, ou são de anon:
`anon_insert_leads`, `anon_insert_funnel`, `anon_read_published_posts`).

## Inventário de uso direto (sem RPC)

- **Worker** (`worker-crawler/src/**`, login crawler, role `authenticated`): coleta_runs (31), djen_dias (7),
  processos (5), partes (4), coleta_config (4), eproc_pendentes/djen_depre/djen_advogados/andamentos (3),
  incidentes (2), djen_link_diag (1), precatorios (2, só smoke `_verify_depre_smoke.ts`; já é admin-only hoje).
  Tudo continua OK com `role = crawler` (FOR-221 passo 0).
- **Frontend /admin** (browser, login admin): `mv_resumo_descobertas` (MV, fora do escopo de policy) e
  `fetchProcessoDetalhe` (processos/cumprimentos/incidentes/partes/andamentos) — **código morto** (a tela usa a RPC
  `buscar_processo_detalhe`). Admin continua OK de qualquer forma.
- **Server functions** (`lead-avulso.functions.ts`, `diag-advogado.functions.ts`): `supabaseAdmin` = service_role → ignora RLS.
- **Edge functions** (`buscar-precatorio`, `capturar-lead-publico`, `enviar-relatorio`, `ingest-djen`): service_role → ignora RLS.
- **Anon / site público**: nenhum uso direto dessas tabelas (o público passa por edge function service_role). Não há
  policy de anon nessas tabelas → nada a preservar.
- **Triggers invoker** que cruzam tabelas do escopo: `sync_em_cumprimento_real` (incidentes → lê cumprimentos),
  `sync_em_cumprimento_on_cumprimento_change` (cumprimentos → escreve incidentes), `trg_partes_qtd_*` (partes). Só
  disparam quando quem escreve é admin/crawler (os únicos que podem escrever) → continuam passando.
- **Funções invoker** que leem as tabelas: `_where_processo_incidente` (monta WHERE, chamada dentro de RPC definer),
  backfills de cron (rodam como postgres). Nenhuma chamada direta por `authenticated` que dependa de RLS aberta.

## Estratégia

1. SQL único em transação: aborta cedo se `public.is_admin_or_crawler()` não existir; para cada tabela
   `drop policy if exists <antiga>` + `drop policy if exists <nova>` + `create policy <tabela>_admin_ou_crawler
   for all to authenticated using ((select public.is_admin_or_crawler())) with check ((select public.is_admin_or_crawler()))`.
   O `(select ...)` vira InitPlan: avaliado 1x por query (tabelas grandes: incidentes 850k+, andamentos).
   Auto-checagem no fim: nenhuma policy `true` para authenticated nas 13 tabelas.
2. Teste pós-aplicação para o SQL Editor (DO + RAISE EXCEPTION com relatório; simula papéis; SAVEPOINT; LIMIT 1).
3. Sandbox local `sql/sandbox/for225_validate_local.sh` (porta 54363): policies ATUAIS do catálogo + helpers iguais
   aos da FOR-221 → aplica → prova matriz de acesso, rollback idêntico e idempotência.
4. Rollback exato no CABEÇALHO do SQL (bloco entre marcadores, executado pelo sandbox) recriando nomes/definições antigas.
5. `critical-rules.md`: uma linha na seção 1 (fora do hunk do PR #60).

## Validação

Sandbox (matriz admin/crawler/parceiro/sem papel/anon/service_role × SELECT/INSERT/UPDATE/DELETE), teste
pós-aplicação, rollback = catálogo idêntico, reaplicar idempotente.

## Dependências / Ordem

FOR-221 aplicada (helpers + `role = crawler` no login do worker + workers renovaram token). **Se aplicar a FOR-225
antes do worker renovar o token, o worker perde acesso direto às tabelas** (lê 0 linhas, escrita falha).

## Limitações / fora do escopo (achados reportados ao lead, NÃO corrigidos aqui)

- MVs sem RLS com SELECT para anon/authenticated: `mv_processos_agrupado` (198k), `mv_advogado_carteira` (84k),
  `mv_resumo_descobertas` (usada pelo /admin direto). MV não tem RLS → só GRANT protege. Parceiro e anon as leem.
- `precatorios_bkp_fonte_null_20261108`: tabela de backup com **RLS desligado** e SELECT para **anon**, colunas
  `cpf_titular`, `cnpj_titular`, `autor` (~8,8k linhas) → **CPF completo exposto pela anon key**. Grave; issue nova.
- `backfill_numero_depre_estado`, `backfill_valor_depre_estado`: RLS desligado, grants anon (só estado de cron; baixo risco).
- `precatorios_publico` (view invoker) com SELECT para authenticated: lê `precatorios` (admin-only) → parceiro vê 0. OK.
