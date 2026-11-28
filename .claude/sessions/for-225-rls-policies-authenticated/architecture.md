# Architecture: FOR-225 — RLS das tabelas de dados só para admin/crawler

## Visão de alto nível

```mermaid
flowchart LR
  subgraph antes
    A1[admin] -->|REST direto| T1[(13 tabelas)]
    C1[crawler] -->|REST direto| T1
    P1[parceiro / sem papel] -->|REST direto: lê/escreve TUDO| T1
  end
  subgraph depois
    A2[admin] -->|USING is_admin_or_crawler| T2[(13 tabelas)]
    C2[crawler] -->|idem| T2
    P2[parceiro / sem papel] -.->|0 linhas / 42501| T2
    P2 -->|RPC security definer c/ guard FOR-221/FOR-220| R[grid / carteira]
    R --> T2
    S[service_role: edge/server fn] -->|BYPASSRLS| T2
  end
```

- **Antes:** `FOR ALL TO authenticated USING (true) [WITH CHECK (true)]` em 13 tabelas.
- **Depois:** uma policy por tabela, `<tabela>_admin_ou_crawler`, `FOR ALL TO authenticated USING ((select
  public.is_admin_or_crawler())) WITH CHECK ((select public.is_admin_or_crawler()))`.

## Componentes impactados

| Componente | Impacto |
|---|---|
| 13 policies em `public` | trocadas (drop + create) |
| `public.is_admin_or_crawler()` (FOR-221) | dependência; NÃO é criada aqui (aborta se ausente) |
| Worker crawler | sem mudança de código; precisa do JWT com `app_metadata.role = 'crawler'` (FOR-221 passo 0) |
| /admin (frontend) | sem mudança; admin passa; uso direto restante é código morto (`fetchProcessoDetalhe`) |
| Edge/server functions | sem impacto (service_role, BYPASSRLS) |
| RPCs `security definer` (grid, carteira) | sem impacto (dono postgres tem BYPASSRLS; sem FORCE RLS) |
| Triggers invoker entre tabelas do escopo | sem impacto (só disparam em escrita de admin/crawler) |
| `docs/technical-context/briefing/critical-rules.md` | +1 linha na seção 1 |

## Decisões

1. **ALL único por tabela, não separar por comando.** O inventário não mostrou ninguém que precise de SELECT sem
   escrita via REST direto (parceiro lê só por RPC — decisão do humano). Padrão da issue.
2. **`(select public.is_admin_or_crawler())`** em vez da chamada nua. A função é `language sql security definer`
   → nunca é inlinada (padrão "SECURITY DEFINER bloqueia inlining"); chamada nua seria avaliada por linha em
   `andamentos`/`incidentes`. O sub-select vira InitPlan (1x por statement). Semântica idêntica (função estável e sem
   argumento). Recomendação oficial do Supabase para RLS.
3. **Nome novo** `<tabela>_admin_ou_crawler` (claro e uniforme). Rollback recria os nomes antigos exatos
   (alguns `admin_all_*`, outros `*_authenticated_all`), incluindo os 2 casos com `with_check` nulo
   (`classificacao_regras`, `coleta_config`) — recriados SEM `WITH CHECK`, como estão hoje.
4. **Idempotência:** `drop policy if exists` da antiga e da nova antes do `create`. Reaplicar = mesmo estado.
5. **Guard de pré-requisito:** `DO` no topo verifica `to_regprocedure('public.is_admin_or_crawler()')` e EXECUTE de
   `authenticated` nela; senão `RAISE EXCEPTION` com mensagem clara ("aplique a FOR-221 antes") → nada é alterado.
6. **Auto-checagem no fim** (dentro da transação): as 13 tabelas têm exatamente 1 policy, a nova, com qual/with_check
   chamando `is_admin_or_crawler`, e nenhuma policy de `public` tem `qual = 'true'` para authenticated. Falhou → RAISE → rollback.
7. **Rollback no cabeçalho** do próprio SQL, entre marcadores `-- ROLLBACK-BEGIN` / `-- ROLLBACK-END`; o sandbox
   extrai e executa esse bloco → prova que o rollback do cabeçalho devolve o catálogo idêntico.
8. **Fora do escopo** (reportar, não corrigir): MVs com grant anon, `precatorios_bkp_fonte_null_20261108` (CPF, RLS
   desligado, grant anon), tabelas de estado de backfill sem RLS. Mudar isso é decisão nova (revoke em MV pode quebrar
   `/admin` que lê `mv_resumo_descobertas` direto) → nova issue.

## Convenções mantidas

- SQL em `sql/AAAA-MM-DD_forNNN_*.sql`, transação, `set local role postgres`, `lock_timeout` curto (DROP/CREATE POLICY
  pega ACCESS EXCLUSIVE na tabela — com worker escrevendo, espera curta é melhor que fila de locks).
- Teste pós-aplicação = 1 `DO` com relatório em `RAISE EXCEPTION` (SQL Editor mostra só o último resultado).
- Sandbox descartável postgres@15, papéis/`auth.jwt()` iguais ao Supabase (molde FOR-221).

## Premissas

- FOR-221 aplicada com a mesma definição de `is_admin()`/`is_admin_or_crawler()` (copiada para o sandbox).
- Workers renovaram o token após o passo 0 da FOR-221.
- Nenhum login além de admin e crawler hoje → nenhum usuário real perde acesso.

## Trade-offs / alternativas

- *Policies separadas SELECT vs escrita*: desnecessário agora; aumentaria superfície.
- *Inline `auth.jwt() -> 'app_metadata' ->> 'role' in (...)`* (como as policies admin-only atuais): evita a
  dependência, mas duplica a regra e não cobre `service_role` por JWT; a issue pede o helper.
- *`FORCE ROW LEVEL SECURITY`*: quebraria RPCs definer. Não.

## Consequências adversas

- Aplicar antes do token do worker ter o claim → worker parado (lê 0, escreve com 42501). Mitigação: ordem no runbook + teste pós-aplicação.
- ACCESS EXCLUSIVE breve em 13 tabelas (inclusive `andamentos`/`incidentes`) durante o commit; `lock_timeout` 15s aborta tudo se houver fila.

## Arquivos

- `sql/2026-11-28_for225_rls_admin_ou_crawler.sql` (novo; contém o ROLLBACK no cabeçalho)
- `sql/2026-11-28_for225_teste_pos_aplicacao.sql` (novo)
- `sql/sandbox/for225_validate_local.sh` (novo)
- `docs/technical-context/briefing/critical-rules.md` (+1 linha)
- `.claude/sessions/for-225-rls-policies-authenticated/{context,architecture,plan}.md`

---

## ✅ Verificação de Consistência

**Data**: 2026-11-28
**Status**: ⚠️ CORRIGIDO

### Checklist
- [x] context.md e architecture.md consistentes (mesmas 13 tabelas, mesma policy, mesmos arquivos)
- [x] Conforme especificação de negócio (issue FOR-225 + decisão do humano: parceiro não escreve, só lê por RPC)
- [x] Conforme padrões do projeto (SQL Editor/DO+RAISE, sandbox local, transação, idempotência)
- [x] Regras: anon continua barrado; nenhum fluxo público depende das tabelas

### Correções Aplicadas
- context.md "Estratégia" previa rollback em arquivo separado implícito; alinhado à decisão 7 (rollback no cabeçalho, executado pelo sandbox).

### Notas
- Achados fora do escopo (MVs/backup com CPF expostos ao anon) vão no relatório ao lead e no PR, não no SQL.
