# Architecture: FOR-235 — painel do incidente na carteira + "Enriquecer precatório"

## Antes → depois

```mermaid
flowchart LR
  subgraph Antes
    G1[Grid da carteira] -->|admin: navega| P1["/admin/processos/$id<br/>buscar_processo_detalhe (processo inteiro)<br/>assert_admin"]
    G1 -.->|parceiro: sem clique| X[ ]
    P1 -->|invoke| EF1["edge disparar-valor-pago"] --> W[(worker /valor-pago)]
  end
  subgraph Depois
    G2[Grid da carteira] -->|admin e parceiro: clique| S["Sheet: IncidenteCard<br/>carteira_incidente_detalhe(carteira, incidente)"]
    S --> L["Consultas ao TJSP<br/>carteira_consultas_pagamento(carteira, depre)"]
    S -->|"Reconsultar (carteira_id)"| EF2["edge disparar-valor-pago<br/>1. enriquecer_reservar (JWT do chamador)<br/>2. worker  3. falha → enriquecer_estornar (service_role)"] --> W
    A["/admin/processos/$id (admin)"] -->|"Reconsultar (sem carteira)"| EF2
    U["/admin/usuarios"] -->|max_enriquecer_mes| T[(usuarios_limites)]
  end
```

## SQL (cortex-v1) — `sql/2026-11-30_for235_carteira_painel_incidente.sql`

Uma transação, idempotente, no molde da FOR-233 (pré-requisitos, `set local role postgres`, guard na 1ª linha,
`revoke … from public, anon`, `grant … to authenticated, service_role`, classificação FOR-221, auto-checagem,
`notify pgrst`).

### Helpers internos (classe `fechada`, sem EXECUTE para login)

- `_carteira_tem_incidente(p_carteira uuid, p_incidente uuid) → boolean`: item `incidente` com esse id **ou** item
  `processo` cujo `processo_id` = o do incidente. Mesma regra de `carteira_marcas_de`.
- `_carteira_tem_depre(p_carteira uuid, p_depre text) → boolean`: existe incidente da carteira (avulso ou via
  processo) com `regexp_replace(numero_depre, '\D', '', 'g') = regexp_replace(p_depre, '\D', '', 'g')`.
- `_enriquecer_limite(p_user uuid) → integer`: linha em `usuarios_limites` → `max_enriquecer_mes` (pode ser `null` =
  ilimitado); sem linha → 1000.
- `_enriquecer_usados_mes(p_user uuid) → integer`: consumos não estornados desde o 1º dia do mês corrente em
  `America/Sao_Paulo`.

### RPCs de leitura (classe `admin_ou_parceiro`)

- `carteira_incidente_detalhe(p_carteira_id uuid, p_incidente_id uuid) → jsonb` —
  `_carteira_guard()`; `_carteira_acesso(carteira)`; incidente fora da carteira → `forbidden` (mesmo erro de carteira
  alheia: não revela existência). Retorna `{ incidente, partes, andamentos, depre, campos }` de **um** incidente, com as
  mesmas formas de `buscar_processo_detalhe` (to_jsonb do incidente; partes com id/papel/nome/advogado_nome/oab;
  andamentos `to_jsonb` ordenados por data desc; depre com os mesmos campos) e `campos` = linha de
  `buscar_campos_grid_processo` daquele incidente. **Não** devolve o processo nem os outros incidentes (o parceiro
  continua sem a ficha do processo — fora do escopo).
- `carteira_consultas_pagamento(p_carteira_id uuid, p_processo_depre text, p_limit integer default 20) → jsonb` —
  guard + acesso + `_carteira_tem_depre`; mesmo corpo/limite (1..50) de `listar_consultas_pagamento`.
- `enriquecer_saldo() → table(limite integer, usados integer)` — `_carteira_guard()`; admin → `(null, 0)` (ilimitado);
  parceiro → limite e usados do `auth.uid()`.

### Limite "Enriquecer precatório"

- `alter table usuarios_limites add column if not exists max_enriquecer_mes integer default 1000
  check (max_enriquecer_mes is null or max_enriquecer_mes >= 0)`. Linhas existentes recebem 1000 (default no `add
  column`). `null` = ilimitado (mesma semântica de `max_carteiras`/`max_itens`).
- Tabela `enriquecer_consumo (id uuid pk default gen_random_uuid(), user_id uuid not null, carteira_id uuid,
  processo_depre text not null, criado_em timestamptz not null default now(), estornado_em timestamptz)`, índice
  `(user_id, criado_em)`. RLS ligada sem policy + `revoke all from anon, authenticated` (1c).
- `enriquecer_reservar(p_processo_depre text, p_carteira_id uuid default null) → jsonb` (classe `admin_ou_parceiro`):
  - `is_admin()` → `{consumo_id: null, limite: null, usados: 0}` (sem carteira exigida; admin sem limite).
  - senão `_carteira_guard()` (só parceiro passa); carteira obrigatória; `_carteira_acesso`; `_carteira_tem_depre`
    (fora → `forbidden`); `pg_advisory_xact_lock` por usuário (duas consultas simultâneas não furam o teto); se
    `limite is not null and usados >= limite` → `raise 'limite_enriquecer'` (errcode `P0001`, `detail` = limite);
    senão insere o consumo e devolve `{consumo_id, limite, usados (já contando este)}`.
  - Formato do DEPRE validado (`\.8\.26\.0500$` depois de trim), igual à edge function.
- `enriquecer_estornar(p_consumo_id uuid) → boolean` (classe `fechada`: só `service_role`) — marca `estornado_em`
  se ainda não estornado. Não é chamável por login: senão o parceiro estornaria a própria consulta bem-sucedida e
  furaria o limite.

### Classificação / testes

- `for221_backup.classificacao`: as 4 RPCs de login como `admin_ou_parceiro`; helpers e `enriquecer_estornar` como
  `fechada` (o teste FOR-221 confere guard e grants).
- `sql/2026-11-30_for235_teste_pos_aplicacao.sql` (1 DO + RAISE, troca de papel/claims como a FOR-232/233, conta
  desativada simulada, nada varre tabela grande; usa uma carteira real com itens se existir).
- `sql/sandbox/for235_validate_local.sh` (Postgres 15; reaproveita o molde da FOR-232/233).

## Edge function (frontend) — `supabase/functions/disparar-valor-pago/index.ts`

1. Sem `Authorization: Bearer` → 401.
2. Cliente Supabase com `apikey` = anon key (fallback service key) e `Authorization` = **o do chamador** → a RPC roda
   como o usuário (`auth.uid()`, papel do JWT, conta desativada respeitada).
3. `enriquecer_reservar(processo_depre, carteira_id)` → `42501` → 403 `{error:'forbidden'}`; `limite_enriquecer` →
   429 `{error:'limite_enriquecer', limite, usados}`; outro erro → 500.
4. Chama o worker como hoje (`origem: 'manual'`).
5. Worker não-2xx ou exceção → se havia `consumo_id`, `enriquecer_estornar` com o **service_role**. `nao_consta` e
   `encontrado` (2xx) contam.
6. Resposta 2xx inclui `saldo: {limite, usados}`.

## Frontend

- **Extração (paridade):** `IncidenteCard`, `RequisitorioDepre`, `ConsultarPagamentoManual`, `AndamentosDoIncidente`,
  `PipelineStepper`, `Field` saem de `routes/admin.processos.$id.tsx` para `components/incidente/incidente-card.tsx`
  **sem mudar o JSX**. Recebem um `carteiraId?` opcional que só muda a fonte do log e o corpo da consulta.
  `/admin/processos/$id` passa a importar daí (paridade conferida no navegador).
- `ConsultasTjspLog`: prop `carteiraId?` → `carteira_consultas_pagamento`; a queryKey inclui a carteira.
- `ConsultarPagamentoManual`: envia `carteira_id`; mostra o saldo devolvido ("Enriquecer precatório: X de Y neste
  mês") quando há limite, mensagens para 403 e 429 ("Limite mensal de Enriquecer precatório atingido (Y). Fale com o
  administrador.").
- `Relatorio`: nova prop `onAbrirIncidente?: (id) => void`. Quando presente, o clique na linha chama ela **para
  qualquer papel** (inclusive parceiro); sem ela, comportamento atual (admin navega; parceiro sem clique).
- `routes/admin.carteiras.$id.tsx`: estado `incidenteAberto`, passa `onAbrirIncidente`, renderiza
  `components/carteira/incidente-painel.tsx` (`Sheet` à direita, largura ~`sm:max-w-3xl`, rolagem interna; carrega
  `carteira_incidente_detalhe`; skeleton; `forbidden` → "Sem acesso a este incidente").
- `lib/api/carteiras.ts`: `fetchIncidenteDaCarteira`, `fetchConsultasPagamentoCarteira`, `fetchSaldoEnriquecer`.
- `/admin/usuarios` (`admin-usuarios.functions.ts` + `routes/admin.usuarios.tsx`): campo "Enriquecer precatório
  (consultas/mês)" junto de "Máx. carteiras"/"Máx. itens", vazio = ilimitado; convidar/listar/atualizar levam
  `max_enriquecer_mes`. Na criação de parceiro sem valor informado, grava 1000.
- Testes vitest dos helpers puros (mensagens de erro, formatação do saldo, normalização) no padrão do repo.

## Convenções mantidas

critical-rules 1/1b/1c; molde FOR-233 de RPC de carteira; `usuarios_limites` só por service_role nas server
functions; "rate limit via banco" (patterns/decisions); `Intl.NumberFormat`; teste pós-aplicação `DO … RAISE`; SQL
antes do frontend.

## Trade-offs e alternativas

- **RPC nova escopada vs abrir `buscar_processo_detalhe` ao parceiro:** a nova entrega só o incidente da carteira; a
  outra exporia o processo inteiro e incidentes fora da carteira.
- **Reserva + estorno vs contar só sucesso depois:** contar depois deixaria N disparos simultâneos passarem do teto
  enquanto o worker trabalha (45–80 s). Reserva com lock fecha isso; o estorno não cobra o cliente por falha nossa
  (captcha).
- **Estorno por service_role na edge function vs RPC do usuário:** RPC do usuário permitiria furar o limite.
- **Edge function vs server function TanStack:** mantida a edge function existente (contrato e deploy conhecidos);
  só ganha autenticação.
- **Sheet vs Drawer:** `Sheet` (lateral) é o pedido ("painel lateral"); Drawer é de baixo para cima.
- **Mês calendário em America/Sao_Paulo** (vs janela móvel de 30 dias): "por mês" do plano contratado.

## Consequências adversas / riscos

- O parceiro passa a ler andamentos e o log de consultas dos incidentes da carteira (decisão de produto).
- A edge function fica mais restrita: chamadas sem login, que hoje funcionam, passam a dar 401/403. Só o admin usa
  hoje, logado.
- Ordem de deploy: SQL → frontend/edge function. Edge function nova com SQL antigo = `enriquecer_reservar` inexistente
  → 500 no reconsultar do admin. Deploy Notes deixam isso explícito.
- `max_enriquecer_mes` novo não está no `types.ts` do Lovable: acesso pelo mesmo cast já usado em `usuarios_limites`.

## Arquivos

cortex-v1: `sql/2026-11-30_for235_carteira_painel_incidente.sql`, `sql/2026-11-30_for235_teste_pos_aplicacao.sql`,
`sql/sandbox/for235_validate_local.sh`, `docs/technical-context/briefing/critical-rules.md` (nota do limite e do
escopo da RPC do painel).
frontend: `supabase/functions/disparar-valor-pago/index.ts`, `src/components/incidente/incidente-card.tsx` (novo),
`src/routes/admin.processos.$id.tsx`, `src/components/consultas-tjsp-log.tsx`, `src/components/processo-incidente/relatorio.tsx`,
`src/routes/admin.carteiras.$id.tsx`, `src/components/carteira/incidente-painel.tsx` (novo), `src/lib/api/carteiras.ts`,
`src/lib/api/processos.ts`, `src/lib/admin-usuarios.functions.ts`, `src/routes/admin.usuarios.tsx`, testes vitest.

---

## ✅ Verificação de Consistência

**Data**: 2026-11-30
**Status**: ✅ APROVADO

### Checklist
- [x] context.md e architecture.md consistentes (painel lateral, admin + parceiro, limite 1000/mês, admin sem limite, endurecimento da edge function)
- [x] Conforme a FOR-235 no Linear (atualizada com a decisão do limite)
- [x] Conforme padrões (critical-rules 1/1b/1c, molde FOR-233, usuarios_limites via service_role, SQL antes do frontend)
- [x] Valores conferidos: 1000/mês, mês em America/Sao_Paulo, `null` = ilimitado, log 1..50

### Notas
Sem nova decisão arquitetural: reaproveita RPC `security definer` com guard de carteira, limite no banco e a edge
function existente. As decisões de produto (quem vê, formato, limite) vieram do humano.
