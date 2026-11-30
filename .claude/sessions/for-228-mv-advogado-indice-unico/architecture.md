# Architecture: FOR-228 — um refresh concorrente para a `mv_advogado_carteira`

## Antes → depois

```mermaid
flowchart LR
  subgraph Antes
    J6["job 6 · :15 toda hora<br/>refresh_mv_advogados() concurrently"] -->|falha: sem índice único| MV1[(mv_advogado_carteira<br/>sem índice)]
    J8["job 8 · 12:00 UTC<br/>refresh_mv_advogado_carteira() concurrently"] -->|falha| MV1
    J7["job 7 · */30<br/>refresh SEM concurrently"] -->|ok, AccessExclusiveLock ~74 s| MV1
  end
  subgraph Depois
    J["refresh-mv-advogado-carteira · 7,37 * * * *<br/>refresh_mv_advogado_carteira() concurrently"] -->|ok, leitura não bloqueia| MV2[(mv_advogado_carteira<br/>+ índice único adv_key)]
  end
```

## Componentes

| Objeto | Mudança |
|---|---|
| `mv_advogado_carteira_adv_key_uidx` | criado (`unique (adv_key)`, sem `where`) — mesmo nome do SQL de 2026-06-29 |
| `public.refresh_mv_advogado_carteira()` | sem mudança (wrapper versionada, `security definer`, fechada) |
| `public.refresh_mv_advogados()` | sem mudança; fica sem job (não é dropada — ver trade-offs) |
| cron `refresh-mv-advogado-carteira` (jobid 8) | reagendado para `7,37 * * * *` (`cron.schedule` com o mesmo nome atualiza o job) |
| cron `refresh-mv-advogados` (6) e `refresh-advogados` (7) | desagendados |

Nenhuma mudança de app, RPC, grant ou frontend. Leitores (`buscar_advogados`, `buscar_advogado_detalhe`, …) não mudam.

## Arquivos

- `sql/2026-11-30_for228_mv_advogado_carteira_refresh.sql` — migration (idempotente) + bloco ROLLBACK comentado
  entre `-- ROLLBACK-BEGIN` / `-- ROLLBACK-END` (padrão dos validadores).
- `sql/2026-11-30_for228_teste_pos_aplicacao.sql` — 1 `DO` que termina em `RAISE EXCEPTION` com o relatório.
- `sql/sandbox/for228_validate_local.sh` — Postgres 15 descartável, schema `cron` simulado (`cron.job`,
  `cron.schedule(name, sched, cmd)` upsert por nome, `cron.unschedule(name)`), MV com o mesmo formato de chave.

## Desenho da migration

1. `set local lock_timeout = '5s'; set local statement_timeout = '120s'` (transação do editor).
2. Guard: se houver `adv_key` duplicada na MV, `raise exception` com a contagem (não cria índice parcial nem segue).
3. `create unique index if not exists mv_advogado_carteira_adv_key_uidx on public.mv_advogado_carteira (adv_key);`
4. `revoke all on public.mv_advogado_carteira from anon, authenticated;` (1c; no-op hoje, defensivo).
5. Jobs: `cron.unschedule` de `refresh-mv-advogados` e `refresh-advogados` só se existirem (checa `cron.job` por nome,
   sem engolir erro genérico); `cron.schedule('refresh-mv-advogado-carteira', '7,37 * * * *', 'select public.refresh_mv_advogado_carteira();')`.
6. Sem `refresh` dentro da migration: o refresh concorrente pode levar minutos e estourar o editor; o próximo tick
   (:07 ou :37) faz o primeiro, e o teste pós-aplicação confere em `cron.job_run_details`.

## Convenções mantidas

- Padrão de MV do repo (`mv_processos_agrupado`, `mv_resumo_descobertas`): índice único + `refresh … concurrently`
  via wrapper `security definer` agendada no pg_cron.
- Regras 1b/1c: nada novo executável/legível por anon/authenticated.
- Teste pós-aplicação no formato `DO … RAISE EXCEPTION` (rollback por construção) e validação local antes.

## Trade-offs e alternativas

- **Cadência 30 min (escolhida)** vs 1 h ou diária: mantém o frescor que o job 7 entrega hoje; concorrente não bloqueia
  leitura, então frequência não pesa para o usuário. Minutos `:07/:37` evitam os jobs de `:00/:15/:30/:45`.
- **Reaproveitar o nome do job 8** (versionado no repo) vs manter o 7: o 8 já chama a wrapper versionada.
- **Não dropar `refresh_mv_advogados()`**: é fechada (sem EXECUTE para login) e está na `for221_backup.classificacao`;
  dropar não traz ganho e mexe na base do teste da FOR-221. Fica documentado como órfã.
- **`create index` comum vs `concurrently`**: o editor roda em transação (concurrently não pode); a MV é pequena.
- Alternativa descartada: só trocar o job 7 para concurrently sem índice — impossível (é o próprio erro).

## Consequências adversas

- Refresh concorrente custa mais CPU/tempo que o não concorrente (faz diff). A 30 min, com ~74 s hoje, folga ampla.
- Se a MV for recriada de novo fora do repo sem o índice, o job volta a falhar — mas agora visível (nada mais "esconde"
  o problema com um refresh bloqueante). Nota no comentário do SQL e na conclusão da issue.

## Riscos de aplicação

- Aplicar fora dos minutos :00 e :30 (o job 7 ainda existe até a migration desagendá-lo e segura lock ~74 s);
  `lock_timeout` de 5 s faz a migration falhar limpa em vez de pendurar.

---

## ✅ Verificação de Consistência

**Data**: 2026-11-30
**Status**: ✅ APROVADO

### Checklist
- [x] context.md e architecture.md consistentes (problema, 3 jobs, cadência 30 min, arquivos)
- [x] Conforme a issue FOR-228 (atualizada no Linear com o diagnóstico real)
- [x] Conforme padrões do projeto (critical-rules 1b/1c, padrão de MV com índice único + wrapper + pg_cron)
- [x] Valores conferidos: ~84 mil linhas, ~74 s, falhas desde 2026-07-27

### Notas
Não há decisão de produto nem arquitetural nova: restaura o desenho já versionado em 2026-06-29. Aplicação em produção
é do humano (freio 3).
