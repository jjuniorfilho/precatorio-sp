# FOR-222 — Carteira: SQL base

Se você está trabalhando nesta feature, certifique-se de atualizar este arquivo plan.md conforme progride.

> Leia antes: `context.md` e `architecture.md` desta sessão; a fonte de verdade é a FOR-220 (`.claude/sessions/for-220-modulo-carteira/`, architecture §2–§4).
> Ordem: **sequencial** (FASE 1 → 2 → 3). O SQL 2 depende das tabelas do SQL 1; o sandbox cresce junto.
> Nada é aplicado em produção. Banco vivo só para metadados.

## FASE 1 — SQL 1 (tabelas + helpers) e sandbox base [Não Iniciada ⏳]

### Escrever `sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql` [Não Iniciada ⏳]
- Cabeçalho: porquê, dependência da FOR-221 (`public.is_admin()`, nome exato), ordem de aplicação, ROLLBACK.
- `begin; set local role postgres;` + `DO` que aborta se `to_regprocedure('public.is_admin()')` for nulo.
- `carteiras`, `carteira_itens`, `usuarios_limites` literais do §2 (checks, uniques parciais, índices parciais, FKs `on delete cascade`).
- RLS on, sem policy; `revoke all ... from public, anon, authenticated`.
- `is_parceiro()`, `is_admin_or_parceiro()`; `revoke all from public, anon, authenticated` + `grant execute to authenticated, service_role`.

### Criar `sql/sandbox/for220_validate_local.sh` (base) [Não Iniciada ⏳]
- initdb efêmero, porta 54362, helpers `psql_`/`val`/`eq`/`falha`/`erro_de`.
- Schema: papéis + default privileges do Supabase, `auth.jwt()`, `auth.uid()`, `auth.users(id, raw_app_meta_data)`, `processos`, `incidentes` (colunas usadas), stub **fiel** de `is_admin()`/`is_admin_or_crawler()` da FOR-221.
- Helper `como <papel_pg> <claims_json> <sql>`: `set local role` + `set local request.jwt.claims`.
- Cenários F1: aplica sem `is_admin()` → falha com mensagem; aplica com; `authenticated`/`anon` sem SELECT/INSERT nas 3 tabelas; `is_parceiro()` true/false; `is_admin_or_parceiro()` para admin/parceiro/crawler/anon; anon sem EXECUTE nos helpers.

### Comentários:

## FASE 2 — SQL 2 (RPCs `carteira_*`) e cenários [Não Iniciada ⏳]

### Escrever `sql/2026-11-28_for220_2_carteiras_rpcs.sql` [Não Iniciada ⏳]
- Helpers internos `_carteira_acesso`, `_carteira_limites` (architecture §3.1).
- 9 RPCs com as assinaturas da architecture §3.2, erros §3.3/§3.4, locks, grants §3.5.

### Cenários no sandbox [Não Iniciada ⏳]
- **Isolamento:** A não lista/lê/renomeia/adiciona/exclui/move/remove na carteira de B (42501); admin lista (`p_owner_id`, `p_todas`) e edita a de B; anon sem EXECUTE; crawler → 42501; id inexistente → 42501.
- **Item:** incidente e processo (`distinct processo_id`); repetir = `ja_existiam`; mesmo item em 2 carteiras; `tipo_invalido`.
- **Nome:** duplicado (case/espacos) → `nome_duplicado`; vazio/81 → `nome_invalido`; mesmo nome em donos diferentes OK.
- **Mover:** sem conversão (tipo mantido); destino com o item → só apaga a origem; mesma carteira; parceiro para carteira alheia → 42501.
- **Limites:** sem linha / null = sem limite; `max_carteiras` estoura com `detail`; lote 5 com cabem 3 → nada inserido, `detail=3`, `hint=max`; admin na carteira do parceiro respeita o limite do parceiro (inclusive no mover entre donos); admin-dono ilimitado.
- **Concorrência:** duas sessões `psql` em background (`&` + `wait`) no mesmo dono, `max_itens=4`, 3 itens cada; a 1ª segura a transação com `pg_sleep` → a 2ª espera o lock e é rejeitada; total final ≤ 4. **Controle negativo:** a mesma corrida com uma cópia da função sem o lock → total 6 (prova que o teste discrimina).
- **Marcas:** avulso, via processo e ambos; só carteiras do usuário logado (admin não vê as do parceiro nas marcas).

### Comentários:

## FASE 3 — Revisão e PR [Não Iniciada ⏳]

### Gate e revisão [Não Iniciada ⏳]
- `fleet-gate.sh`; code-reviewer (1 subagente por vez).

### Pre-PR e PR [Não Iniciada ⏳]
- `/engineer:pre-pr` (branch-* um de cada vez) → `/engineer:pr` base `main`, conta `jjuniorfilho`. Não mover status no Linear.

### Comentários:
