# FOR-222 — Carteira: SQL base

Se você está trabalhando nesta feature, certifique-se de atualizar este arquivo plan.md conforme progride.

> Leia antes: `context.md` e `architecture.md` desta sessão; a fonte de verdade é a FOR-220 (`.claude/sessions/for-220-modulo-carteira/`, architecture §2–§4).
> Ordem: **sequencial** (FASE 1 → 2 → 3). O SQL 2 depende das tabelas do SQL 1; o sandbox cresce junto.
> Nada é aplicado em produção. Banco vivo só para metadados.

## FASE 1 — SQL 1 (tabelas + helpers) e sandbox base [Completada ✅]

### Escrever `sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql` [Completada ✅]
- Cabeçalho: porquê, dependência da FOR-221 (`public.is_admin()`, nome exato), ordem de aplicação, ROLLBACK.
- `begin; set local role postgres;` + `DO` que aborta se `to_regprocedure('public.is_admin()')` for nulo.
- `carteiras`, `carteira_itens`, `usuarios_limites` literais do §2 (checks, uniques parciais, índices parciais, FKs `on delete cascade`).
- RLS on, sem policy; `revoke all ... from public, anon, authenticated`.
- `is_parceiro()`, `is_admin_or_parceiro()`; `revoke all from public, anon, authenticated` + `grant execute to authenticated, service_role`.

### Criar `sql/sandbox/for220_validate_local.sh` (base) [Completada ✅]
- initdb efêmero, porta 54362, helpers `psql_`/`val`/`eq`/`falha`/`erro_de`.
- Schema: papéis + default privileges do Supabase, `auth.jwt()`, `auth.uid()`, `auth.users(id, raw_app_meta_data)`, `processos`, `incidentes` (colunas usadas), stub **fiel** de `is_admin()`/`is_admin_or_crawler()` da FOR-221.
- Helper `como <papel_pg> <claims_json> <sql>`: `set local role` + `set local request.jwt.claims`.
- Cenários F1: aplica sem `is_admin()` → falha com mensagem; aplica com; `authenticated`/`anon` sem SELECT/INSERT nas 3 tabelas; `is_parceiro()` true/false; `is_admin_or_parceiro()` para admin/parceiro/crawler/anon; anon sem EXECUTE nos helpers.

### Comentários:
- O SQL 1 sem `is_admin()` aborta com "Aplique a FOR-221 …" e não cria nada (testado).
- **Desvio consciente do §2 da FOR-220:** os índices `carteira_itens(processo_id)`/`(incidente_id)` ficaram **não parciais**. Achado do code-reviewer, confirmado num cluster com 201k linhas: o DELETE em cascata das FKs (`where incidente_id = $1`, sem `tipo=`) não usa índice parcial → seq scan em `carteira_itens` a cada processo/incidente apagado (merges de legado da fase 3). Os índices cheios servem às marcas e aos merges igualmente.

## FASE 2 — SQL 2 (RPCs `carteira_*`) e cenários [Completada ✅]

### Escrever `sql/2026-11-28_for220_2_carteiras_rpcs.sql` [Completada ✅]
- Helpers internos `_carteira_acesso`, `_carteira_limites` (architecture §3.1).
- 9 RPCs com as assinaturas da architecture §3.2, erros §3.3/§3.4, locks, grants §3.5.

### Cenários no sandbox [Completada ✅]
- **Isolamento:** A não lista/lê/renomeia/adiciona/exclui/move/remove na carteira de B (42501); admin lista (`p_owner_id`, `p_todas`) e edita a de B; anon sem EXECUTE; crawler → 42501; id inexistente → 42501.
- **Item:** incidente e processo (`distinct processo_id`); repetir = `ja_existiam`; mesmo item em 2 carteiras; `tipo_invalido`.
- **Nome:** duplicado (case/espacos) → `nome_duplicado`; vazio/81 → `nome_invalido`; mesmo nome em donos diferentes OK.
- **Mover:** sem conversão (tipo mantido); destino com o item → só apaga a origem; mesma carteira; parceiro para carteira alheia → 42501.
- **Limites:** sem linha / null = sem limite; `max_carteiras` estoura com `detail`; lote 5 com cabem 3 → nada inserido, `detail=3`, `hint=max`; admin na carteira do parceiro respeita o limite do parceiro (inclusive no mover entre donos); admin-dono ilimitado.
- **Concorrência:** duas sessões `psql` em background (`&` + `wait`) no mesmo dono, `max_itens=4`, 3 itens cada; a 1ª segura a transação com `pg_sleep` → a 2ª espera o lock e é rejeitada; total final ≤ 4. **Controle negativo:** a mesma corrida com uma cópia da função sem o lock → total 6 (prova que o teste discrimina).
- **Marcas:** avulso, via processo e ambos; só carteiras do usuário logado (admin não vê as do parceiro nas marcas).

### Comentários:
- Saída do sandbox (`bash sql/sandbox/for220_validate_local.sh`, 2026-11-28): **132 ✔, 0 ✘, "TODOS OS CENÁRIOS OK"** (116 na 1ª versão + 16 do pre-PR). Resumo por bloco:
  - F1: pré-requisito FOR-221 (aborta), RLS on/sem policy nas 3 tabelas, anon/authenticated sem privilégio apesar do default privileges, service_role mantém escrita em `usuarios_limites`, `is_parceiro`/`is_admin_or_parceiro` por papel (admin ✔, parceiro ✔, crawler ✘, sem papel ✘, service_role ✔), anon sem EXECUTE, índices não parciais.
  - Privilégios: 9 RPCs anon ✘ / authenticated ✔; 4 helpers internos sem EXECUTE.
  - Isolamento: PA não lista/lê/renomeia/adiciona/exclui/remove/move na de B (42501), nem com `p_owner_id`/`p_todas`; lote misto no remover → 42501 e nada apagado; id inexistente = forbidden; admin lista (`p_owner_id`, `p_todas`), lê, renomeia e adiciona na de B; crawler e logado sem papel → 42501; anon → permission denied; service_role sem dono → `owner_obrigatorio`; dono inexistente → `owner_invalido`.
  - Itens: incidente 1/0 → 0/1; processo dedup (2 incidentes do mesmo processo = 1 item) e idempotente; id inexistente ignorado; `tipo_invalido`; mesmo item em 2 carteiras; `qtd_itens/qtd_incidentes`; `itens_listar` com CNJs.
  - Nome: duplicado por caixa/espaços, vazio, 81 chars, mesmo nome em donos diferentes OK, renomear duplicado.
  - Mover: mesma carteira no-op; destino com o item → só apaga a origem; processo continua processo; parceiro → carteira alheia 42501; excluir leva os itens.
  - Limites: sem linha/NULL = sem limite; `limite_carteiras` detail=4; lote 5 com cabem 3 → `limite_itens|3|8` e nada inserido; 3 novos + 5 existentes cabem; cheio → `|0|8`; só existentes → OK; admin na carteira do parceiro, admin movendo para parceiro cheio e admin criando para o parceiro → limite do parceiro; admin-dono ignora 0/0; admin na carteira de outro admin = sem limite; service_role respeita o limite do dono.
  - Concorrência: 2 sessões `psql` em paralelo (`&` + `wait`), `max_itens=4`, 3 itens cada → total 3, sessão 2 `limite_itens|1|4`. **Controle negativo** com o lock trocado por no-op → total 6 (o teste discrimina). SQL 2 reaplicado em seguida (reaplicável).
  - Marcas: via processo (I11, I12), avulso em 2 carteiras (I21), sem marca (I31); admin só vê as dele; PB só as dele; service_role nenhuma.
- Revisão (code-reviewer): sem achado grave. Corrigidos: (1) índices não parciais (acima); (2) deadlock `excluir × mover` — o mover trava as carteiras (`for update`, ordem por id) antes do item, e carteira sumida vira `conflito` 40001; (3) corrida checar→apagar no `remover_itens` — a autorização foi junto para o DELETE. Teto de tamanho do array: decidido depois pelo humano (500 por chamada), ver o último comentário.
- Não testado em concorrência: `criar` × `max_carteiras` (mesmo padrão de lock do adicionar) e `excluir × mover` (o fix foi feito por análise).

## FASE 3 — Revisão e PR [Completada ✅]

### Gate e revisão [Completada ✅]
- `fleet-gate.sh`; code-reviewer (1 subagente por vez).

### Pre-PR e PR [Completada ✅]
- `/engineer:pre-pr` (branch-* um de cada vez) → `/engineer:pr` base `main`, conta `jjuniorfilho`. Não mover status no Linear.

### Comentários:
- Pre-PR: `branch-master-docs-checker` — alinhado; único desalinhamento é a spec mãe da FOR-220 (§2 e §12) ainda dizer "índices parciais". Não editada aqui (fica no checkout principal; cabe ao lead).
- Pre-PR: `test-planner-branch` — 6 lacunas, todas cobertas: (1) **bug real**: o SQL 2 aplicava sem o SQL 1 (plpgsql só valida na 1ª chamada) → guard de pré-requisito no SQL 2 + teste; (2) papel forjado em `user_metadata` não vale; (3) FKs em cascata (incidente, processo, usuário); (4) limite com `p_tipo='processo'`; (5) mover item de processo já no destino (dedup NULL-safe); (6) mover entre donos com exatamente 1 vaga (off-by-one).
- PR aberto: https://github.com/jjuniorfilho/precatorio-sp/pull/61 (base `main`). Status do Linear não movido (instrução do lead).
- Pós-PR (decisão do humano, 2026-11-28): teto de 500 ids por chamada em `carteira_adicionar`/`carteira_remover_itens`/`carteira_marcas` → `lote_grande` 22023 (detail=500), antes de lock/escrita; helpers `_carteira_max_lote()`/`_carteira_checa_lote()`. Sandbox: **143 ✔, 0 ✘** (132 + 9 cenários de lote + 2 checagens de privilégio dos helpers novos).
