# Architecture: FOR-232 + FOR-233 (parte SQL)

## 1. Antes × depois

```mermaid
flowchart LR
  subgraph Antes
    A1[is_admin] -->|claim admin / service_role| R1[true]
    A2[is_parceiro] -->|claim parceiro| R2[true]
    A3[is_admin_or_crawler] --> A1
    A3 -->|claim crawler| R3[true]
  end
  subgraph Depois
    B1[is_admin] -->|service_role| T1[true]
    B1 -->|claim admin| D[_conta_desativada]
    B2[is_parceiro] -->|claim parceiro| D
    B3[is_admin_or_crawler] --> B1
    B3 -->|claim crawler| D
    D -->|auth.users PK: banned_until > now| N[nega]
  end
```

- `is_admin_or_parceiro()` (= `is_admin() or is_parceiro()`) e os `assert_*` (`assert_admin`,
  `assert_admin_or_crawler`, `assert_admin_or_parceiro`, `_carteira_guard`) **não mudam de texto**: herdam a regra.
- `is_internal_call()` não muda: sem JWT (cron, SQL Editor) ou em trigger o `assert_*` continua passando.
- `service_role` não tem `sub` → `auth.uid()` nulo → nunca "desativada".

## 2. Componentes

### SQL A — `sql/2026-11-29_for232_233_1_desativacao_imediata.sql`
1. Pré-requisitos: FOR-221 (`is_admin`, `is_admin_or_crawler`, `for221_backup.classificacao`), FOR-222 (`is_parceiro`),
   coluna `auth.users.banned_until`.
2. Drift: `md5(prosrc)` de `is_admin()`, `is_admin_or_crawler()`, `is_parceiro()` igual ao texto dos arquivos aplicados
   (FOR-221/FOR-222) ou ao desta versão (reaplicação). Outro texto → aborta sem mudar nada.
3. Backup (`for221_backup.for232_funcoes`, só 1ª execução) com def + prosrc + ACL.
4. Helper novo `public._conta_desativada()` — `language sql stable security definer set search_path = public`:
   `select exists (select 1 from auth.users u where u.id = auth.uid() and u.banned_until > now())`.
   EXECUTE só `service_role` (os helpers são security definer do postgres, então chamam como dono).
5. `create or replace` dos 3 helpers (assinatura, volatilidade, security definer, search_path e ACL mantidos).
   `CASE` para curto-circuito: o lookup só acontece quando o claim já daria acesso.
6. Classificação: `_conta_desativada` = `helper`.
7. Auto-checagem (ACL, md5 novo, atributos) — qualquer falha desfaz tudo.

### SQL B — `sql/2026-11-29_for232_233_2_carteira_obter_e_marcas.sql`
- `carteira_obter(p_carteira_id uuid)` → mesmas colunas de `carteira_listar`.
- `carteira_marcas_de(p_carteira_id uuid, p_incidente_ids uuid[])` → mesmo retorno de `carteira_marcas`, restrito
  àquela carteira; mesma regra "1 linha por incidente × carteira" (data mais antiga; empate → `incidente`).
- Os dois: `perform public._carteira_guard();` na 1ª linha, depois `_carteira_acesso` (dono ou admin; inexistente =
  `forbidden`, não deixa sondar ids). `carteira_marcas_de` também aplica `_carteira_checa_lote` (teto 500).
- Grants: revoke public/anon; grant authenticated, service_role. Classe `admin_ou_parceiro` (a varredura do teste da
  FOR-221 passa a cobri-los).
- Ajuste no `for220_3` (FOR-226): a auto-checagem contava "exatamente 4 em `admin_ou_parceiro`"; passa a contar só as
  4 funções dela, para a reaplicação não quebrar depois deste SQL. Não muda nada em produção (só o texto do arquivo).
- `notify pgrst, 'reload schema'`.

### Teste C — `sql/2026-11-29_for232_233_teste_pos_aplicacao.sql`
Um DO, termina em RAISE EXCEPTION. Catálogo; papéis ativos; conta desativada simulada dentro de sub-bloco desfeito
(insert de usuário fake em `auth.users` com `banned_until`; se o insert falhar, `update` de `banned_until` de um usuário
existente, também desfeito); varredura de todas as RPCs classificadas + `carteira_*` → `forbidden`; 13 tabelas por
ctid → 0 linhas; `EXPLAIN` das policies → InitPlan; FOR-233 contra uma carteira real (se houver), comparando com
`carteira_marcas` do dono.

### Sandbox D — `sql/sandbox/for232_233_validate_local.sh`

## 3. Convenções mantidas
- Migrations numeradas por data, idempotentes, drift por md5, backup em `for221_backup`, ROLLBACK-BEGIN/END no
  cabeçalho, auto-checagem, teste pós-aplicação em DO com RAISE final, sandbox descartável.
- Policies `(select helper())` (InitPlan).

## 4. Trade-offs / alternativas
- **Overload `carteira_marcas(uuid[], uuid)`** (sugestão do Linear): rejeitado. Com overloads o PostgREST escolhe pela
  lista de nomes de argumentos e costuma funcionar, mas: (a) a auto-checagem e o teste da FOR-229 agregam md5 por
  `proname` e quebrariam; (b) qualquer default no 2º parâmetro deixa a chamada atual `{p_incidente_ids}` ambígua
  (PGRST203). Nome novo = risco zero.
- **Checar `banned_until` só em `is_admin`/`is_admin_or_parceiro`** (comentário inicial): insuficiente — o crawler
  e o parceiro chegam por `is_admin_or_crawler`/`is_parceiro`. A decisão final lista todos.
- **Tratar usuário inexistente em `auth.users` como negado**: rejeitado (os testes existentes usam `sub` fictício e
  `service_role` não tem `sub`; e excluir usuário não é o fluxo decidido).

## 5. Consequências
- +1 lookup por PK em `auth.users` por statement/RPC para logins com papel (admin, crawler, parceiro). Desprezível.
- `auth.users` passa a ser lida em todo request com papel: se um dia o `postgres` perder SELECT em `auth.users`, os
  helpers quebram para todos os logins (fechado: `_carteira_limites` já depende disso em produção).
- Conta desativada: corte no próximo statement (sem esperar o JWT expirar).

## 6. Arquivos
- novos: `sql/2026-11-29_for232_233_1_desativacao_imediata.sql`, `sql/2026-11-29_for232_233_2_carteira_obter_e_marcas.sql`,
  `sql/2026-11-29_for232_233_teste_pos_aplicacao.sql`, `sql/sandbox/for232_233_validate_local.sh`
- alterados: `sql/2026-11-28_for220_3_grid_p_carteira_id.sql` (só a auto-checagem), `docs/technical-context/briefing/critical-rules.md`,
  `docs/technical-context/briefing/backend-conventions.md`

---

## ✅ Verificação de Consistência

**Data**: 2026-11-29
**Status**: ⚠️ CORRIGIDO

### Checklist
- [x] context.md e architecture.md consistentes (mesmos arquivos, mesma abordagem)
- [x] Conforme especificação (comentários de decisão da FOR-232; descrição da FOR-233)
- [x] Conforme padrões (§1b/§1c critical-rules, backend-conventions FOR-221/FOR-229)
- [x] Regras conferidas: dono ou admin; parceiro nunca vê carteira de terceiro; teto 500

### Correções Aplicadas
- Linear sugere `carteira_marcas(p_ids, p_carteira_id)` e `carteira_obter(id)`; adotado `carteira_marcas_de` e
  `p_carteira_id` (motivos no §4). Registrado no contrato (plan.md) para o frontend.
