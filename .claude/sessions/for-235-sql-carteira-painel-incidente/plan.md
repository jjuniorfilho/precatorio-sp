# FOR-235 — SQL do painel do incidente na carteira + "Enriquecer precatório"

Se você está trabalhando nesta feature, certifique-se de atualizar este arquivo plan.md conforme progride.

Escopo desta worktree: o SQL (cortex-v1). Frontend e edge function têm o próprio plano em
`frontend/.claude/sessions/for-235-carteira-painel-incidente/plan.md` e dependem deste SQL (contrato das RPCs).
Ordem: FASE 1 → 2 → 3 sequencial. O frontend pode começar em paralelo à FASE 2 (o contrato fica fixo ao fim da FASE 1).

## FASE 1 [Completada ✅]

Migration `sql/2026-11-30_for235_carteira_painel_incidente.sql` (molde FOR-233).

### Pré-requisitos e limite [Completada ✅]

- Checagem de FOR-222/226/229/232/233 (helpers, classe `admin_ou_parceiro`, `usuarios_limites`, `carteira_obter`).
- `usuarios_limites.max_enriquecer_mes integer default 1000` + check `>= 0 or null`.
- `enriquecer_consumo` (+ índice `(user_id, criado_em)`, RLS sem policy, revoke anon/authenticated).

### Helpers e RPCs [Completada ✅]

- Helpers `fechada`: `_carteira_tem_incidente`, `_carteira_tem_depre`, `_enriquecer_limite`, `_enriquecer_usados_mes`.
- `carteira_incidente_detalhe`, `carteira_consultas_pagamento`, `enriquecer_saldo`, `enriquecer_reservar`
  (`admin_ou_parceiro`); `enriquecer_estornar` (só service_role).
- Grants (revoke public/anon; authenticated+service_role nas de login; só service_role no estorno e helpers),
  classificação FOR-221, auto-checagem, `notify pgrst`, bloco ROLLBACK.
- Contrato JSON documentado no cabeçalho (o frontend usa).

### Comentários:
- `enriquecer_reservar` tem o guard na 1ª linha (admin passa e retorna sem consumir logo depois) para manter a convenção que a varredura FOR-221 e a auto-checagem conferem.
- Erro de limite: `limite_enriquecer` (P0001), `detail` = limite, `hint` = usados — a edge function lê `message`/`details`/`hint` do PostgREST.
- O teste pós-aplicação reserva de verdade para um parceiro dono real (se houver) e o RAISE final desfaz.

## FASE 2 [Completada ✅]

### Sandbox `sql/sandbox/for235_validate_local.sh` [Completada ✅]

Molde FOR-232/233. Casos: admin / parceiro dono / parceiro alheio / login sem papel / anon / conta desativada em
cada RPC; incidente avulso e via processo; incidente fora da carteira → `forbidden`; DEPRE com e sem pontuação;
limite (sem linha → 1000; `null` → ilimitado; teto atingido → `limite_enriquecer`; estorno libera; mês anterior não
conta; duas sessões simultâneas não furam o teto); `enriquecer_estornar` negado para authenticated; idempotência;
rollback; varredura FOR-221 (`sql/2026-11-28_for221_2_teste_pos_aplicacao.sql`) sem falhas.

### Teste pós-aplicação `sql/2026-11-30_for235_teste_pos_aplicacao.sql` [Completada ✅]

1 DO + RAISE, troca de papel/claims, conta desativada simulada, carteira real se houver; nada varre tabela grande.
Rodado também no sandbox.

### Comentários (FASE 2):
- Sandbox: 79 checagens verdes na 1ª execução. Base = setup da FOR-232/233 (cadeia real FOR-221→233) + colunas reais de djen_depre/log. Varredura for221_2: 35 ok; teste FOR-232/233: 246 ok; teste FOR-235: 40 ok; controle negativo (grant anon) acusado; rollback + reaplicação.

## FASE 3 [Em Progresso ⏰]

### Garantias, docs e PR [Em Progresso ⏰]

- code-reviewer: sem CRITICAL/HIGH. MEDIUMs corrigidos: teto de tentativas (2× limite, estornadas incluídas) e 3/min para proteger o portal do TJSP; teste pós-aplicação com negativos sobre a carteira REAL (carteira inexistente daria forbidden mesmo sem guard); DEPRE canônico (`_depre_canonico`) em reserva, log e acesso; `_carteira_tem_depre` partindo do btree de `numero_depre`. Escopo do parceiro (ler a ficha de qualquer incidente que ponha na carteira) levado ao humano: aceito como produto.
- master-docs-checker: alinhado; ALTA corrigida antes do primeiro push — detalhe do endurecimento da edge function tirado dos docs deste repo público (fica no Linear e no PR privado do frontend); histórico local reescrito para não carregar o texto antigo. BAIXAS: canonicalização depois do guard; critical-rules explicita que a proteção do TJSP não vale para o admin.
- `critical-rules.md`: decisão de escopo e regra do limite na seção da FOR-220.

- code-reviewer + verificação adversarial (rodar sandbox, ler diff, conferir corpo das RPCs contra as definições de
  produção de 2026-11-30).
- `critical-rules.md`: nota do limite "Enriquecer precatório" e da RPC do painel (parceiro lê só o incidente da carteira).
- PR cortex-v1 com descrição neutra (repo público); Deploy Notes: aplicar SQL → teste → só então o frontend.
