# Context: FOR-228 — crons de refresh da `mv_advogado_carteira`

Issue: https://linear.app/forjuris/issue/FOR-228 · Branch: `fleet/for-228-mv-advogado-indice-unico` · Modo: frota autônoma (2026-11-30)

## ⚠️ Regras Críticas do Projeto (trechos que se aplicam)

Fonte completa: `docs/technical-context/briefing/critical-rules.md`.

- **1b (FOR-221):** nunca `EXECUTE` para `anon`/`PUBLIC` em função de `public`; função só de cron/trigger/interna →
  `revoke execute ... from authenticated`. Ao recriar com `CREATE OR REPLACE`, o grant existente é mantido.
- **1c (FOR-229):** toda MV em `public` leva `revoke all on <mv> from anon, authenticated`; ao recriar MV (`drop` + `create`),
  refazer o `revoke`. O /admin lê MV só por RPC `security definer` com guard.
- SQL é aplicado pelo humano no SQL Editor do Supabase (projeto Lovable `56a5acbb-…`); o editor mostra só o último
  resultado → teste pós-aplicação = 1 `DO` que termina em `RAISE EXCEPTION` com o relatório.
- Validar SQL num Postgres 15 local descartável antes de pedir para aplicar (`sql/sandbox/*_validate_local.sh`).
- Repo cortex-v1 é **público**: descrição de PR neutra (este bug não é de segurança).

## Problema (diagnóstico feito com dado real, 2026-11-29/30, só leitura)

Três jobs do pg_cron atualizam a mesma MV `public.mv_advogado_carteira` (módulo Advogados: `buscar_advogados*`):

| jobid | nome | agenda | comando | estado |
|---|---|---|---|---|
| 6 | `refresh-mv-advogados` | `15 * * * *` | `select public.refresh_mv_advogados()` → `refresh … concurrently` | **falha em toda execução desde 2026-07-27 23:15 UTC** |
| 7 | `refresh-advogados` | `*/30 * * * *` | `refresh materialized view mv_advogado_carteira` (**sem** concurrently) | ok, ~74 s por execução |
| 8 | `refresh-mv-advogado-carteira` | `0 12 * * *` | `select public.refresh_mv_advogado_carteira()` → `refresh … concurrently` | **falha desde 2026-07-27** |

Erro de 6 e 8: `cannot refresh materialized view "public.mv_advogado_carteira" concurrently` — a MV não tem **nenhum**
índice. O SQL de 2026-06-29 (`sql/2026-06-29_refresh_mv_advogado_carteira_cron.sql`) criava
`mv_advogado_carteira_adv_key_uidx (adv_key)`; a MV foi recriada em ~27/07 fora dos repos (nem cortex-v1 nem
frontend têm esse `drop/create`) e o índice não voltou. O job 7 também nasceu fora do repo.

Efeito real (a issue original dizia "dados congelados"; corrigido no Linear):
1. Dados **não** estão congelados (o job 7 refresca a cada 30 min).
2. A cada 30 min o job 7 segura `AccessExclusiveLock` na MV por ~74 s: leitura do módulo Advogados espera ou toma
   `lock_timeout` (já deu falso ✘ no teste pós-aplicação da FOR-232/233).
3. ~25 falhas/dia em `cron.job_run_details`; três jobs fazendo o mesmo trabalho.

Fatos da MV: ~84 mil linhas, 23 MB, dono `postgres`, sem grant para `anon`/`authenticated` (1c já ok).
`adv_key` = `coalesce(oab_normalizada, 'NOME:' || upper(advogado_nome))`, é o `GROUP BY` da definição e nunca é nula
(`advogado_nome is not null` no `where`) → chave única natural. As duas funções wrapper são `security definer`,
`search_path=public`, classe `fechada`, sem EXECUTE para anon/authenticated.

## Meta

Um único job, `refresh … concurrently` (sem bloquear leitura), na mesma cadência de hoje (30 min), sem falhas.

## Estratégia (direcional)

Uma migration SQL idempotente: recria o índice único em `adv_key` (com checagem de duplicata antes), consolida os 3
jobs num só (`refresh-mv-advogado-carteira`, a cada 30 min, chamando a wrapper versionada) e desagenda 6 e 7.
Teste pós-aplicação em `DO … RAISE EXCEPTION`. Validação local em Postgres 15 com `cron` simulado.

## Validação

- Sandbox local: índice criado, `refresh concurrently` passa, duplicata aborta com mensagem clara, consolidação dos jobs
  idempotente (rodar 2x), rollback restaura o estado.
- Produção (depois do humano aplicar): teste pós-aplicação + 1º `succeeded` do job consolidado em `cron.job_run_details`.

## Dependências / limitações

- Aplicação é do humano (produção). Não há código de app; o frontend não muda.
- `create index` comum (não concurrently): o SQL Editor roda em transação. Com 84 mil linhas leva < 1 s; pede
  `ShareLock` (bloqueia o refresh, não a leitura). `lock_timeout` curto + aplicar fora dos minutos :00/:30 (job 7).
- Fora do escopo: descobrir quem recriou a MV em 27/07; revisar outras MVs.
