# Architecture: FOR-229 — data "na carteira desde" + fechar leitura não-admin sem RLS

## 1. Visão geral

| | Antes | Depois |
|---|---|---|
| `carteira_marcas` | `(incidente_id, carteira_id, nome, tipo)`; `union all` pode dar 2 linhas por incidente × carteira (avulso + processo) | `(incidente_id, carteira_id, nome, tipo, adicionado_em)`; 1 linha por incidente × carteira, data mais antiga |
| `carteira_mover_item` "movido" | item leva o `created_at` da origem | `created_at = now()` (data de entrada NESTA carteira) |
| MVs e tabelas de estado sem RLS | `authenticated` (qualquer login) lê pela REST | só `postgres`/`service_role` (crons e RPCs `security definer` seguem lendo como dono) |
| resumo de descobertas no /admin | `.from("mv_resumo_descobertas")` | `.rpc("resumo_descobertas_mv")` com `assert_admin()` |

```mermaid
flowchart LR
  subgraph Arquivo1[for229_1 carteira_data]
    M[carteira_marcas +adicionado_em] --- MV[carteira_mover_item created_at=now]
  end
  subgraph Arquivo2[for229_2 fecha leitura]
    R1[revoke MVs/estado sem leitor direto] --- RPC[resumo_descobertas_mv + guard + classificacao admin]
    R1 --- SEQ[sequências: sem anon, sem setval p/ authenticated]
  end
  subgraph Arquivo2b[for229_2b depois do frontend]
    R2[revoke select mv_resumo_descobertas de authenticated]
  end
  FE[frontend processos.ts:144 troca .from por .rpc] --> Arquivo2b
  Arquivo2 --> FE
```

## 2. Parte A — `sql/2026-11-29_for229_1_carteira_data.sql`

Uma transação, idempotente:
1. **Pré-requisitos**: `carteira_itens` (FOR-222) e `_carteira_guard()`.
2. **Drift**: `md5(prosrc)` de cada função tem de ser o vivo de 2026-11-29 ou o desta versão (reaplicação):
   - `carteira_marcas(uuid[])` vivo `a356d8b3d55440550a171fe8248533e3`
   - `carteira_mover_item(uuid,uuid)` vivo `da94d2214586189380c937a2a84c637d`
   Os textos vivos são idênticos aos do `sql/2026-11-28_for220_2_carteiras_rpcs.sql` (o sandbox prova: carrega o
   arquivo real e confere os mesmos md5).
   No `carteira_marcas` também confere o `RETURNS` (vivo = 4 colunas; novo = 5).
3. **Backup** em `for221_backup.for229_funcoes` (def, prosrc, acl; só a 1ª execução; sem acesso de anon/authenticated).
4. **carteira_marcas**: `drop function` + `create` (o tipo de retorno muda) + `revoke all from public, anon` +
   `grant execute to authenticated, service_role` (mesma ACL de antes: `postgres=X, authenticated=X, service_role=X`).
   Corpo: mesmos dois ramos (avulso; via processo), agregados com `distinct on (incidente_id, carteira_id)` ordenado
   por `created_at`, `tipo = 'processo'` (empate → `incidente`). Saída ordenada por incidente e nome, como hoje.
   - **Decisão (mais simples para o frontend):** 1 linha por incidente × carteira; `tipo` = o do item mais antigo.
     O frontend agrupa por incidente sem deduplicar. Hoje a grid usa as marcas só para nome/ícone; o tipo
     de cobertura completo está no painel Itens (`carteira_itens_listar`).
5. **carteira_mover_item**: `create or replace` (mesma assinatura → ACL preservada) com o texto vivo e só a linha
   `update public.carteira_itens set carteira_id = p_destino, created_at = now() where id = p_item_id;`.
   O ramo "já existia no destino" já só apaga a origem; o item do destino fica intacto.
6. **Auto-checagem**: colunas do retorno, ACL das duas, md5 novos.

**ROLLBACK** (cabeçalho, entre `ROLLBACK-BEGIN/END`): drop + `execute def` do backup para `carteira_marcas` + grants;
`execute def` para `carteira_mover_item`. Datas já regravadas por um mover não voltam (aceitável: só itens
movidos depois da aplicação, e a semântica nova é a decidida).

## 3. Parte B — inventário e ações

Inventário de catálogo em produção (2026-11-29, só leitura): objetos de `public` com algum privilégio para
`authenticated`, fora as tabelas com RLS + policy só admin/crawler (FOR-225) ou com RLS e nenhuma policy.

| Objeto | Tipo | RLS | Quem lê direto | Ação |
|---|---|---|---|---|
| `mv_processos_agrupado` | MV | n/a | ninguém autenticado (RPC `buscar_processos_agrupado` é `security definer`; cron `refresh_mv_processos_agrupado` como postgres) | arquivo 2: `revoke all from anon, authenticated` |
| `mv_advogado_carteira` | MV | n/a | ninguém autenticado (`buscar_advogados`, `buscar_advogado_detalhe`, `set_parceria_status` são `security definer`; crons 7/8 como postgres) | arquivo 2: `revoke all from anon, authenticated` |
| `mv_resumo_descobertas` | MV | n/a | **/admin**: `frontend src/lib/api/processos.ts:144` (`fetchResumoDescobertas`, usado em `src/routes/admin.processos.tsx:268`) | arquivo 2: RPC `resumo_descobertas_mv()` + revoke dos privilégios que não são SELECT; arquivo 2b: `revoke select from authenticated` |
| `backfill_numero_depre_estado` | tabela sem RLS | não | ninguém autenticado (cron 17 `backfill_numero_depre_tick` como postgres) | arquivo 2: `revoke all from anon, authenticated` |
| `backfill_valor_depre_estado` | tabela sem RLS | não | ninguém autenticado (`backfill_valor_depre_tick` `security definer`, sem EXECUTE para authenticated) | arquivo 2: `revoke all from anon, authenticated` |
| `djen_advogados_id_seq`, `djen_depre_id_seq`, `djen_link_diag_id_seq` | sequência | n/a | worker pode inserir nas tabelas como `authenticated` (login crawler, "Opção B" em `worker-crawler/src/supabase.ts`) → precisa `USAGE` (nextval do default) | arquivo 2: `revoke all from anon`; `revoke update from authenticated` (setval); mantém `select, usage` |
| `precatorios_publico` | view `security_invoker=true` | herda de `precatorios` (policy só admin) | frontend/edge (service_role ou admin) | nada (já protegida pela RLS da base) |
| `mv_partes_passivas_mais_comuns` | MV | n/a | já sem privilégio para anon/authenticated | nada (o teste confere) |

Não há outras views/MVs/tabelas sem RLS em `public` com privilégio para `authenticated`. Tabelas com RLS ligado e
policy só admin/crawler (FOR-225) ou sem policy ficam como estão.

**RPC nova** `public.resumo_descobertas_mv() returns table(periodo text, dimensao text, chave text, n bigint)`:
`language plpgsql stable security definer set search_path = public`; 1ª instrução
`perform public.assert_admin(); /* FOR-221 guard */`; `return query select ... from public.mv_resumo_descobertas`.
`revoke all from public, anon`; `grant execute to authenticated, service_role`. Registrada em
`for221_backup.classificacao` como `('resumo_descobertas_mv', 'admin', 'FOR-229: frontend src/lib/api/processos.ts (resumo de descobertas)')`,
`on conflict (nome) do update` (idempotente). Assim o `for221_2` a varre (sem papel e crawler → forbidden) e o
drift 4.1 da FOR-221 (função de public fora da classificação) continua limpo.

**Por que o 2b é separado:** o revoke de `select` antes do deploy do frontend deixaria o card de resumo do
/admin/processos vazio (o código atual engole o erro e devolve zeros). Ordem: arquivo 2 → deploy do frontend com
`.rpc` → arquivo 2b. O 2b aborta se a RPC não existir.

**Default privileges:** o schema `public` ainda dá ALL para `anon`/`authenticated` em tabela/MV/sequência nova
criada por `postgres`. Mudar isso é decisão arquitetural (afeta toda migration do Lovable) e fica fora daqui. Em vez
disso o teste pós-aplicação acusa qualquer MV ou tabela sem RLS em `public` com SELECT para `anon`/`authenticated`.

## 4. Parte C — testes

- `sql/2026-11-29_for229_teste_pos_aplicacao.sql`: um `DO` com `RAISE EXCEPTION` final (rollback por construção).
  Catálogo (colunas de `carteira_marcas`, ACLs, classificação, sem MV/tabela sem RLS legível; tolera
  `mv_resumo_descobertas` com SELECT de authenticated se o 2b ainda não foi aplicado, e diz isso), chamadas por papel:
  admin `resumo_descobertas_mv` ok; parceiro e sem papel `forbidden`; `carteira_marcas(array[]::uuid[])` ok para
  parceiro; `select from mv_*`/`backfill_*` como parceiro e sem papel → negado. Nada varre tabela grande.
- `sql/sandbox/for229_validate_local.sh` (porta 54365): FOR-221 real (modo sandbox) → FOR-222 SQL 1/2 reais (md5
  igual ao de prod) → objetos com a ACL de prod → arquivos 1, 2, 2b. Cenários: data mais antiga avulso+processo, 1
  linha por incidente × carteira, tipo do mais antigo, mover reseta a data, "já existia" mantém a do destino,
  revokes por papel, RPC nova com guard (admin ok, parceiro/sem papel/crawler forbidden, anon negado), drift aborta
  sem alterar, idempotência, 2b antes do 2 aborta, ROLLBACK de cada arquivo, for221_2 e teste pós-aplicação com 0 falhas.

## 5. Convenções mantidas

- `begin; set local role postgres; set local lock_timeout`; pré-requisitos com mensagem clara; drift por md5 do
  `prosrc` (padrão FOR-226); backup em `for221_backup`; ROLLBACK entre marcadores no cabeçalho; teste final em
  `RAISE EXCEPTION`; sandbox com Postgres 15 local.
- Guard FOR-221 na 1ª linha de RPC nova; classificação atualizada.
- Repo público: comentários e PR descrevem a função ("restringe leitura ao admin"), sem detalhar exposição.

## 6. Trade-offs e alternativas

- `carteira_marcas` devolvendo os 2 tipos (2 linhas): mais informação, mas o frontend teria de deduplicar e decidir a
  data. Rejeitado: 1 linha é o contrato que a grid quer.
- Converter `mv_resumo_descobertas` em RPC `security invoker` + policy: MV não tem RLS. Rejeitado.
- Revogar tudo no arquivo 2: quebra o card do /admin até o deploy do frontend. Rejeitado → 2b.
- Revogar `usage` das sequências de `authenticated`: quebraria insert do worker com login crawler. Rejeitado.

## 7. Consequências adversas

- `drop function carteira_marcas` invalida planos em cache das sessões; inofensivo. Chamador em produção hoje: a fase 6
  do frontend ainda não está no ar (coluna extra é aditiva para quem já consome por nome).
- Mover zera a "data na carteira" do item (por decisão).

## 8. Arquivos

Criados: `sql/2026-11-29_for229_1_carteira_data.sql`, `sql/2026-11-29_for229_2_fecha_leitura_nao_admin.sql`,
`sql/2026-11-29_for229_2b_fecha_mv_resumo_descobertas.sql`, `sql/2026-11-29_for229_teste_pos_aplicacao.sql`,
`sql/sandbox/for229_validate_local.sh`. Alterado: `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql` (contagem
informativa de funções executáveis por authenticated inclui a RPC nova), `docs/technical-context/briefing/critical-rules.md`
(regra: MV/tabela sem RLS nova em `public` precisa de `revoke` de anon/authenticated) se couber no plano.

---

## ✅ Verificação de Consistência

**Data**: 2026-11-29
**Status**: ⚠️ CORRIGIDO

### Checklist
- [x] context.md e architecture.md consistentes (mesmos arquivos, mesma decisão de 1 linha por incidente × carteira)
- [x] Conforme a issue FOR-229 e a decisão de 2026-11-29 do plan.md da FOR-220 (data mais antiga; mover grava now();
      "já existia" mantém o destino)
- [x] Conforme padrões do projeto (critical-rules 1b: guard na 1ª linha, security definer, classificação)
- [x] Valores conferidos (md5 vivos, ACLs, linha do frontend)

### Correções Aplicadas
- O prompt previa revogar as sequências de `authenticated`; o worker pode usar login `authenticated`, então só
  `UPDATE` sai de `authenticated` (USAGE fica).
- `mv_partes_passivas_mais_comuns` já está fechada; entra só como conferência no teste.

### Notas
- Frontend precisa trocar 1 chamada: `src/lib/api/processos.ts:144`.
