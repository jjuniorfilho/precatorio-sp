# FOR-232 + FOR-233 (parte SQL) — desativação imediata + carteira_obter / carteira_marcas_de

Se você está trabalhando nesta feature, certifique-se de atualizar este arquivo plan.md conforme progride.

## CONTRATO (para o frontend — FOR-232 e FOR-233)

### Desativação de conta (FOR-232)
- Nenhuma assinatura muda. `is_admin()`, `is_parceiro()`, `is_admin_or_crawler()`, `is_admin_or_parceiro()` (todos
  `() → boolean`) passam a devolver `false` quando `auth.users.banned_until > now()` para o `auth.uid()`.
- Efeito para o login desativado com JWT ainda válido, a partir do próximo request:
  - toda RPC com guard (`assert_*`, `_carteira_guard`) → erro `forbidden` (SQLSTATE `42501`, message `forbidden`);
  - as 13 tabelas com policy `*_admin_ou_crawler` → 0 linhas na leitura; escrita negada pela RLS.
- O frontend já traduz `forbidden`. Sugestão (não obrigatória): ao receber `forbidden` de um login que antes tinha
  acesso, fazer `signOut()` e mandar para `/admin/login`.
- Reativar (`ban_duration: "none"` → `banned_until` nulo) restaura o acesso no próximo request.
- Chamadas sem JWT (pg_cron, SQL Editor) e `service_role` (server functions) não são afetadas.
- **Obrigatório no PR de frontend da FOR-232 (achado do pre-pr):** as server functions que validam só o claim
  (`ensureAdmin` em `src/lib/admin-usuarios.functions.ts`, `consulta-oab.functions.ts`, `blog-queue.functions.ts`;
  `getClaims` em `src/integrations/supabase/auth-middleware.ts`) e depois agem como `service_role` NÃO são cortadas por
  este SQL. Nelas a desativação só vale quando o JWT expira.
  Correção: em `ensureAdmin`, conferir também o ban do `sub` (`supabaseAdmin.auth.admin.getUserById(sub)` →
  `banned_until`) ou chamar `rpc('is_admin')` com o JWT do próprio usuário.
- **Follow-up (issue nova sugerida):** policies antigas que comparam `auth.jwt() -> 'app_metadata' ->> 'role'` direto
  (migrations do frontend: `blog_post_queue`, `blog_posts`, `comunicacoes_agendadas`, `lead_precatorios`,
  `precatorios_pagamentos`, …) ignoram o ban até o JWT expirar. Conferir em prod com
  `select tablename, policyname, qual from pg_policies where qual like '%app_metadata%'` e migrar para
  `(select public.is_admin())`.

### `carteira_obter(p_carteira_id uuid)` (FOR-233) — NOVA
- Retorno: `TABLE(id uuid, owner_id uuid, nome text, qtd_itens bigint, qtd_incidentes bigint, created_at timestamptz, updated_at timestamptz)`
  — mesmas colunas e semântica de uma linha de `carteira_listar` (reusa o tipo `Carteira`).
- Chamada PostgREST: `supabase.rpc("carteira_obter", { p_carteira_id })` → array com 1 linha (0 só em corrida com exclusão).
- Acesso: dono da carteira ou admin. Erros:
  - `forbidden` (42501): sem papel admin/parceiro, crawler, conta desativada, carteira de outro dono (parceiro), id
    inexistente ou nulo (inexistente também é `forbidden`, como em todas as `carteira_*`: não deixa sondar ids);
  - anon: `permission denied` (sem EXECUTE).

### `carteira_marcas_de(p_carteira_id uuid, p_incidente_ids uuid[])` (FOR-233) — NOVA
- Retorno: `TABLE(incidente_id uuid, carteira_id uuid, nome text, tipo text, adicionado_em timestamptz)` — idêntico a
  `carteira_marcas`, só que restrito à carteira `p_carteira_id` (de qualquer dono, se quem chama é admin).
- Uma linha por incidente presente na carteira (avulso ou via processo). Avulso e via processo → a data mais antiga e
  o `tipo` desse item (empate: `incidente`). Incidente fora da carteira não volta.
- Chamada PostgREST: `supabase.rpc("carteira_marcas_de", { p_carteira_id, p_incidente_ids })`.
- Erros: `forbidden` (mesmas regras de `carteira_obter`); `lote_grande` (22023, detail `500`) com mais de 500 ids;
  anon `permission denied`. `p_incidente_ids` nulo ou vazio → 0 linhas.
- `carteira_marcas(p_incidente_ids uuid[])` continua **igual** (marcas das carteiras do usuário logado). Não há
  overload: nome novo de propósito (sem ambiguidade no PostgREST).

## ORDEM DE APLICAÇÃO (humano, SQL Editor, um por vez)

Pré-requisitos já em produção: FOR-221, FOR-225, FOR-222, FOR-226, FOR-229.

1. `sql/2026-11-29_for232_233_1_desativacao_imediata.sql` (aborta sozinho se algum helper mudou desde os arquivos da FOR-221/222)
2. `sql/2026-11-29_for232_233_2_carteira_obter_e_marcas.sql`
3. `sql/2026-11-29_for232_233_teste_pos_aplicacao.sql` → esperado "FOR-232/233 TESTE: 0 falha(s)"
4. `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql` (fora dos minutos :00/:30, por causa do cron jobid 7) e
   `sql/2026-11-28_for225_teste_pos_aplicacao.sql` → 0 falhas
5. Conferir os workers (`node worker-crawler/scripts/status-quadro.mjs`): o login crawler segue processando.

**Dependência com o frontend:** os SQL 1 e 2 são seguros ANTES do deploy do frontend — não mudam assinatura nem
retorno de nada que o frontend no ar chama (só criam 2 funções novas e trocam o corpo de 3 helpers). O frontend da
FOR-233 (usar `carteira_obter`/`carteira_marcas_de`) e o da FOR-232 (desativar/reativar) só podem ir ao ar DEPOIS
do SQL 2 / SQL 1, respectivamente. (Sem o SQL 1, desativar funciona, mas com janela de até ~1 h.)

Rollback: bloco ROLLBACK-BEGIN/END no cabeçalho de cada SQL (SQL 2 antes do SQL 1).

## FASE 1 — SQL A: desativação imediata [Completada ✅]

### Capturar md5 dos helpers vivos [Completada ✅]
Aplicar FOR-221/FOR-222 reais no sandbox e registrar `md5(prosrc)` de `is_admin`, `is_admin_or_crawler`, `is_parceiro`.

### Escrever o SQL A [Completada ✅]
Pré-requisitos, drift, backup `for221_backup.for232_funcoes`, `_conta_desativada()`, 3 helpers, classificação,
auto-checagem, ROLLBACK no cabeçalho.

## FASE 2 — SQL B: carteira_obter + carteira_marcas_de [Completada ✅]
(pode ser escrita em paralelo à fase 1; aplicação depois dela)

### Escrever o SQL B [Completada ✅]
Funções, grants, classificação `admin_ou_parceiro`, notify pgrst, auto-checagem, ROLLBACK.

### Ajustar auto-checagem do for220_3 [Completada ✅]
Contar só as 4 funções dele em `admin_ou_parceiro`.

## FASE 3 — Teste pós-aplicação [Completada ✅]
(depende de 1 e 2)
Um DO; catálogo; ativos; desativado simulado em sub-bloco desfeito; varredura de guard; 13 tabelas por ctid;
EXPLAIN InitPlan; FOR-233 contra carteira real.

## FASE 4 — Sandbox [Completada ✅]
(depende de 1–3)
Cadeia real FOR-221 → 225 → 222 → 226 → 229 → A/B; baselines; drift; idempotência; casos funcionais; InitPlan +
pg_stat_user_functions; testes FOR-221/225/novo; controle negativo; rollback; reaplicação.

## FASE 5 — Docs [Completada ✅]
critical-rules.md (exceção CPF/CNPJ do parceiro; desativação imediata) e backend-conventions.md (helpers).

### Comentários (fases 1–5)
- md5 vivos dos helpers = texto dos arquivos FOR-221/FOR-222 aplicados (is_admin 854eed82…, is_admin_or_crawler
  aa4f3e78…, is_parceiro 9453e27a…). Se prod divergir, o SQL 1 aborta sem mudar nada → capturar a definição viva.
- Custo medido no sandbox (pg_stat_get_xact_function_calls, 2003 linhas): 1 chamada do helper + 1 lookup por
  tabela/cláusula por statement (SELECT de 1 tabela = 1; join de 2 tabelas = 2; UPDATE = 2, USING + WITH CHECK).
- Teste pós-aplicação: insert de usuário fictício em auth.users; se recusado (trigger/privilégio), update de
  banned_until de um usuário existente não-crawler — os dois desfeitos. Se ambos falharem, o teste reporta falha.
- for220_3 (FOR-226): auto-checagem passou a contar só as 4 funções dela (senão a reaplicação abortaria depois do SQL 2).
- Sandbox: 81 ✔ / 0 ✘; teste novo 238 ok; for221_2 27 ok; for225 84 ok; controles negativos acusam helper antigo e policy sem (select …).

### Pre-PR (2026-11-29)
- master-docs-checker: alinhado; nits corrigidos (papel parceiro em §1b, referência às exceções, classes em
  backend-conventions). Sem ADR formal para a exceção LGPD (registrada em critical-rules, como a FOR-172/173).
- code-reviewer: sem defeito bloqueante. Corrigido: fallback do teste escolhe usuário não-admin/não-crawler em ordem
  fixa e lista triggers de auth.users no relatório; nota do rollback. Lacunas de escopo (frontend ensureAdmin e
  policies antigas por claim) registradas acima e no critical-rules §1b.
- Nome dos arquivos com prefixo for232_233 (pedido do lead), um arquivo por issue (1 = FOR-232, 2 = FOR-233).
- Sandbox depois dos ajustes: 81 ✔ / 0 ✘.

## FASE 6 — pre-pr + PR [Completada ✅]

- PR: https://github.com/jjuniorfilho/precatorio-sp/pull/65 (base main; status no Linear não movido — fica com o lead)
