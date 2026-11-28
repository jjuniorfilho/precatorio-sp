# Architecture: FOR-222 — Carteira: SQL base

> Referência: `cortex-v1/.claude/sessions/for-220-modulo-carteira/architecture.md`. As seções §2 (modelo), §3 (papéis) e §4 (RPCs) de lá valem **sem alteração**. Este documento detalha só o que lá ficou implícito, para que o SQL seja escrito sem decisões novas no meio do código.

## 1. Visão de alto nível

**Antes:** não existe nenhum dado por usuário; o único papel efetivo é `admin`. Depois da FOR-221: `is_admin()` e `is_admin_or_crawler()` existem; `anon`/`PUBLIC` sem `EXECUTE` nas RPCs.

**Depois desta issue:** três tabelas privadas, dois helpers de papel e 9 RPCs `carteira_*` executáveis só por `authenticated` (com guard de papel dentro). Nenhuma função existente muda. A grid ainda não conhece carteira (fase 3).

```mermaid
flowchart LR
  JWT["auth.jwt() app_metadata.role"] --> ISA["is_admin() (FOR-221)"]
  JWT --> ISP["is_parceiro()"]
  ISA --> IAP["is_admin_or_parceiro()"]
  ISP --> IAP
  subgraph RPC["RPCs carteira_* (plpgsql, security definer)"]
    G["guard: is_admin_or_parceiro()"] --> ACC["_carteira_acesso(id) → owner (dono ou admin, senão 42501)"]
    ACC --> LIM["_carteira_limites(owner) → max_carteiras, max_itens (null = sem limite; dono admin = null)"]
    LIM --> LOCK["pg_advisory_xact_lock(hashtext('carteira:'||owner))"]
  end
  IAP --> G
  LOCK --> T[("carteiras · carteira_itens · usuarios_limites<br/>RLS on, sem policy, revoke anon/authenticated")]
```

## 2. Componentes e arquivos

| Arquivo | Conteúdo |
|---|---|
| `sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql` | Guard de pré-requisito (`is_admin()`), 3 tabelas literais do §2, índices, RLS, revokes, `is_parceiro()`, `is_admin_or_parceiro()`. |
| `sql/2026-11-28_for220_2_carteiras_rpcs.sql` | 2 helpers internos (`_carteira_acesso`, `_carteira_limites`) + 9 RPCs. |
| `sql/sandbox/for220_validate_local.sh` | initdb efêmero na porta 54362, schema mínimo, stub fiel do `is_admin()` da FOR-221, os 2 SQL e os cenários. |

## 3. Detalhamento (o que o §4 deixou implícito)

### 3.1 Helpers internos (não são RPC)
- `_carteira_acesso(p_carteira_id uuid) returns uuid` → `owner_id`. Carteira inexistente **ou** de outro dono para não-admin → `raise 'forbidden' errcode 42501`. Não distinguir "não existe" de "não é sua" evita enumerar ids.
- `_carteira_limites(p_owner uuid, out max_carteiras int, out max_itens int)`. Se o dono é admin → ambos `null` (sem limite). "Dono é admin" = `p_owner = auth.uid() and is_admin()` **ou** `auth.users.raw_app_meta_data->>'role' = 'admin'` (cobre o admin agindo na carteira de outro admin). Sem linha em `usuarios_limites` → `null`.
- Os dois: `revoke all from public, anon, authenticated`. Só são chamados de dentro das RPCs (`security definer`, mesmo dono).

### 3.2 Assinaturas
| Função | Retorno | Notas |
|---|---|---|
| `carteira_listar(p_owner_id uuid default null, p_todas boolean default false)` | `table(id, owner_id, nome, qtd_itens bigint, qtd_incidentes bigint, created_at, updated_at)` | Não-admin ignora os dois parâmetros. `qtd_incidentes` = distintos de avulsos ∪ incidentes dos processos. |
| `carteira_criar(p_nome text, p_owner_id uuid default null)` | `uuid` | Não-admin ignora `p_owner_id`. Dono nulo (service_role sem `p_owner_id`) → `'owner_obrigatorio'` 22023. |
| `carteira_renomear(p_carteira_id uuid, p_nome text)` | `void` | |
| `carteira_excluir(p_carteira_id uuid)` | `void` | Cascade nos itens. |
| `carteira_adicionar(p_carteira_id uuid, p_incidente_ids uuid[], p_tipo text default 'incidente')` | `table(inseridos int, ja_existiam int)` | `p_tipo` fora de `incidente`/`processo` → `'tipo_invalido'` 22023. Ids que não existem em `incidentes` são ignorados. |
| `carteira_mover_item(p_item_id uuid, p_destino uuid)` | `text`: `'movido'` \| `'ja_existia_no_destino'` \| `'mesma_carteira'` | Lock dos dois donos, em ordem fixa (evita deadlock). |
| `carteira_remover_itens(p_item_ids uuid[])` | `int` (removidos) | Qualquer item de carteira proibida → 42501 no lote inteiro. Id inexistente é ignorado. |
| `carteira_itens_listar(p_carteira_id uuid)` | `table(id, tipo, processo_id, incidente_id, processo_cnj, incidente_cnj, created_at)` | `incidente_cnj = coalesce(i.cnj, i.numero_incidente)`; `processo_cnj` vem do processo do item ou do processo do incidente. |
| `carteira_marcas(p_incidente_ids uuid[])` | `table(incidente_id, carteira_id, nome, tipo)` | Só carteiras com `owner_id = auth.uid()`. |

### 3.3 Nome
`btrim`; vazio ou > 80 → `'nome_invalido'` 22023 (o check da tabela daria 23514 genérico). Duplicado no mesmo dono (`lower(btrim)`) → `unique_violation` capturado → `'nome_duplicado'` P0001.

### 3.4 Limites (sempre do dono)
- **Carteiras** (`criar`): `count(*) >= max_carteiras` → `'limite_carteiras'` P0001, `detail = max`.
- **Itens** (`adicionar`): o limite é a **soma das linhas** de `carteira_itens` em todas as carteiras do dono (o mesmo item em duas carteiras conta duas vezes; §4 "a soma do mesmo dono"). Novos = alvos distintos que ainda não estão naquela carteira. `atual + novos > max` → `'limite_itens'` P0001, `detail = greatest(max - atual, 0)`, `hint = max`, nada inserido.
- **Mover** entre donos diferentes (só admin chega lá): conta +1 no dono do destino; estouro → mesmo `limite_itens`. Mesmo dono ou destino já com o item → sem checagem (o total não sobe).
- Lock `pg_advisory_xact_lock(hashtext('carteira:'||owner::text))` antes de contar, em `criar`/`adicionar`/`mover`.

### 3.5 Grants
Todas as 9: `revoke all from public, anon`; `grant execute to authenticated, service_role`. Os helpers de papel: idem. Tabelas: `revoke all from public, anon, authenticated` (o `service_role` mantém o acesso padrão; é ele quem escreve `usuarios_limites` pela server function da fase 8).

## 4. Convenções mantidas
- RPC `security definer` + `set search_path = public` + RLS sem policy.
- Erros de negócio via `raise exception '<código>' using errcode/detail/hint` (introduzido na FOR-220 §9).
- `begin; … commit;` com ROLLBACK no cabeçalho; `set local role postgres` (mesmo padrão da FOR-221) para que os objetos nasçam com dono `postgres`.

## 5. Premissas e limitações
- Papel vem do JWT (stale até o refresh); limites vêm da tabela (valem na hora). Herdado da FOR-220 §10.
- `auth.users.raw_app_meta_data` é lido só para isentar dono admin. Ler `auth.users` em função `security definer` é seguro (owner `postgres`); a ressalva da FOR-220 §11 era sobre guardar os **limites** no JWT.
- `carteira_marcas` não checa cada incidente: ela só devolve carteiras do próprio usuário, então não há vazamento.

## 6. Trade-offs
| Decisão | Alternativa | Por quê |
|---|---|---|
| "Não encontrada" = `forbidden` | erro 404 separado | Não permite sondar ids de carteiras alheias. |
| Ids inexistentes ignorados em `adicionar` | erro | A grid sempre passa ids reais; um incidente apagado entre a página e o clique não deve derrubar o lote. |
| Helpers internos `_carteira_*` | repetir o código nas 9 | Uma regra de acesso e uma regra de limite só. |
| Isenção do dono admin lendo `auth.users` | só `owner = auth.uid() and is_admin()` | Sem isso, um admin agindo na carteira de outro admin cairia num limite que ninguém configurou para admin. Na prática `usuarios_limites` de admin fica vazio, então o efeito é o mesmo; a leitura é defensiva. |

## 7. Consequências adversas
- Nenhuma em produção até o humano aplicar. Depois de aplicar: 3 tabelas vazias e 11 funções novas; nada existente muda.
- `carteira_listar` com `p_todas` faz agregação sobre todas as carteiras; volume esperado pequeno.

---

## ✅ Verificação de Consistência

**Data**: 2026-11-28
**Status**: ✅ APROVADO

### Checklist
- [x] context.md e architecture.md consistentes (mesmos 3 arquivos, mesma dependência FOR-221, mesmo escopo excluindo a fase 3)
- [x] Conforme a especificação de negócio (FOR-220 §2–§4 e o escopo do lead): itens incidente/processo, mover sem conversão, lote inteiro rejeitado com `detail`/`hint`, vazio = sem limite, limite do dono mesmo quando o admin age, admin-dono ilimitado, marcas só do usuário logado
- [x] Conforme os padrões do projeto (SQL versionado + ROLLBACK, sandbox executável, RPC `security definer` + RLS sem policy)
- [x] Valores e regras conferidos (nome 1–80; `max_* >= 0`; null = sem limite; porta do sandbox 54362)

### Notas
- Detalhes novos (não contradizem a FOR-220): helpers internos `_carteira_acesso`/`_carteira_limites`; "não encontrada" vira `forbidden`; `nome_invalido`, `tipo_invalido` e `owner_obrigatorio` como erros 22023; isenção do dono admin lendo `auth.users`; `carteira_listar` também devolve `updated_at`. O frontend (fase 6) deve tratar esses códigos.
- `is_admin()` da FOR-221 aceita `service_role` como admin. As RPCs tratam isso: `service_role` sem `auth.uid()` precisa passar `p_owner_id` para criar.
- **Desvio do §2 (pós-revisão):** índices `carteira_itens(processo_id)` e `(incidente_id)` não parciais — o DELETE em cascata das FKs não usa índice parcial. Ver plan.md, comentários da fase 1.
- `carteira_mover_item` trava as duas carteiras antes do item (evita deadlock com `carteira_excluir`); `carteira_remover_itens` repete a autorização no DELETE.
- **Teto de lote (decisão do humano, 2026-11-28):** `carteira_adicionar`, `carteira_remover_itens` e `carteira_marcas` rejeitam mais de 500 ids por chamada com `'lote_grande'` (errcode 22023, `detail = '500'`), antes de qualquer lock ou escrita. É independente do limite comercial do login. A constante fica num único helper interno, `_carteira_max_lote()`, e a checagem em `_carteira_checa_lote(uuid[])`; nenhum dos dois tem EXECUTE para anon/authenticated. NULL e array vazio seguem sem erro.
- **Erros para o frontend (fase 6), lista completa:** `forbidden` 42501 · `limite_carteiras` P0001 (detail = max) · `limite_itens` P0001 (detail = cabem mais, hint = max) · `nome_duplicado` P0001 · `nome_invalido`, `tipo_invalido`, `owner_obrigatorio`, `owner_invalido` 22023 · `lote_grande` 22023 (detail = 500) · `conflito` 40001.
