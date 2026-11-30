# Context: FOR-235 — painel lateral do incidente na carteira + "Enriquecer precatório"

Issue: https://linear.app/forjuris/issue/FOR-235 (sub-issue da FOR-220) · Modo: frota autônoma (2026-11-30)

Duas worktrees, uma issue:
- **SQL** — cortex-v1, branch `fleet/for-235-sql-carteira-painel-incidente` (esta pasta de sessão).
- **Frontend + edge function** — repo frontend (privado), branch `fleet/for-235-carteira-painel-incidente`,
  sessão `.claude/sessions/for-235-carteira-painel-incidente/` (mesmo context/architecture, com o plano de frontend).

## ⚠️ Regras Críticas do Projeto (trechos que se aplicam)

Fonte completa: `docs/technical-context/briefing/critical-rules.md`.

- **1 (CPF):** o perfil `parceiro` vê CPF/CNPJ completo na grid Processo × Incidente e nas carteiras (exceção aprovada
  na FOR-220). Vale para "Documento do titular" no painel.
- **1b (FOR-221):** nunca `EXECUTE` para `anon`/`PUBLIC`; RPC nova chamável por login = `security definer`,
  `set search_path = public`, guard na 1ª linha. Guard de carteira: `public._carteira_guard()` (admin ou parceiro) +
  `public._carteira_acesso(carteira)` (dono ou admin; inexistente → `forbidden`). Registrar a RPC em
  `for221_backup.classificacao` (classe `admin_ou_parceiro`; função só interna/serviço → `fechada`) — o teste
  `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql` varre por essa lista. Papel sempre via helpers (`is_admin()`,
  `is_parceiro()`…), nunca lendo `auth.jwt()` direto (conta desativada corta na hora, FOR-232).
- **1c (FOR-229):** tabela nova sem policy → `revoke all … from anon, authenticated`; o /admin lê por RPC com guard.
- **3 (valores):** centavos (bigint) no banco; exibir com `Intl.NumberFormat('pt-BR')`.
- SQL aplicado pelo humano no SQL Editor (projeto `56a5acbb-…`); teste pós-aplicação = 1 `DO … RAISE EXCEPTION`.
  Validar antes num Postgres 15 local (`sql/sandbox/*_validate_local.sh`).
- Repo cortex-v1 é **público**: PR do cortex-v1 com descrição neutra; detalhe de segurança só no Linear e no PR do
  frontend (privado).
- Ordem de deploy: **SQL antes do frontend** (lição FOR-220: frontend mergeado antes do SQL quebrou ~45 min).

## Problema

Na carteira (`/admin/carteiras/$id`) só aparece a grid. O admin precisa sair para `/admin/processos/$id` para ver a
ficha do incidente; o parceiro não vê de jeito nenhum (FOR-223 tirou o clique da linha). Quem trabalha a carteira
precisa da ficha completa sem sair dela.

## Meta (decisões do humano, 2026-11-29/30)

1. Clicar numa linha da grid da carteira abre um **painel lateral** com o card completo do incidente — o mesmo de
   `/admin/processos/$id` (`IncidenteCard`): cabeçalho, fase atual + previsão de OC + stepper, todos os campos
   (ofício deferido/expedido/rejeitado, data-base, elegível, possivelmente pago, cessão, acordo homologado, valor pago,
   titular .0500, documento do titular, qtd. partes ativas, último andamento, parte ativa + advogados, ente devedor,
   DEPRE, saldo DEPRE), bloco Requisitório · DEPRE (classe, data-base, ente, origem, valor, andamentos do requisitório,
   Consultas ao TJSP, botão "Reconsultar valor pago") e andamentos do incidente. Vale para **admin e parceiro**.
2. Parceiro só abre incidentes das carteiras dele; admin abre de qualquer carteira.
3. Parceiro pode reconsultar o valor pago com limite **"Enriquecer precatório"**: por login, padrão **1.000 consultas
   por mês**, o admin altera em `/admin/usuarios` (junto com os limites de carteiras e itens) conforme o plano. Admin
   não tem limite.
4. Fora do escopo: abrir `/admin/processos/$id` para o parceiro.

## Endurecimento da edge function `disparar-valor-pago`

A função passa a exigir login e a aplicar o limite: admin, ou parceiro dono da carteira que contém o DEPRE, dentro do
teto mensal. O motivo e o detalhe estão no Linear (FOR-235) e no PR do frontend.

## Fatos de produção usados no desenho (só leitura)

- Card hoje lê: `buscar_processo_detalhe(p_incidente_id)` (jsonb do **processo inteiro**: processo, cumprimentos,
  incidentes, partes, andamentos, depre) e `buscar_campos_grid_processo(p_processo_id)` (valor_pago, titular_nome,
  titular_documento, acordo_homologado, data_ultimo_andamento por incidente) — ambas `assert_admin()`.
  Log: `listar_consultas_pagamento(p_processo_depre, p_limit)` — `assert_admin()`.
- Reconsultar: `supabase.functions.invoke("disparar-valor-pago", { body: { processo_depre } })` → worker
  `POST https://crawler.forjuris.com.br/valor-pago` (`X-Worker-Secret`), 45–80 s, ~33% falha (captcha).
- Limites: `public.usuarios_limites(user_id, max_carteiras, max_itens, updated_at)`, RLS sem policy, só service_role;
  gravada pelas server functions `src/lib/admin-usuarios.functions.ts` (convidar/listar/atualizar, `ensureAdmin`).
  `null` = ilimitado. Lida no banco por `_carteira_limites(p_owner)`.
- Helpers existentes: `_carteira_guard()`, `_carteira_acesso(uuid)` (retorna o owner), `is_admin()`, `is_parceiro()`.
- Grid da carteira: `components/processo-incidente/relatorio.tsx` (`role`, `carteiraId`); `podeAbrir = role !== 'parceiro'`
  navega para `/admin/processos/$id`. Existem `components/ui/sheet.tsx` e `drawer.tsx`.

## Estratégia (direcional)

- **SQL (cortex-v1):** RPC `carteira_incidente_detalhe(carteira, incidente)` com o card de UM incidente (sem o resto
  do processo); `carteira_consultas_pagamento(carteira, depre, limit)`; limite em `usuarios_limites.max_enriquecer_mes`
  (default 1000) + tabela de consumo + `enriquecer_reservar` / `enriquecer_estornar` (só service_role) /
  `enriquecer_saldo`. Classificação FOR-221, teste pós-aplicação, sandbox.
- **Edge function:** exige usuário; reserva via RPC com o JWT do chamador; estorna (service_role) se o worker falhar.
- **Frontend:** extrair o card para componente reutilizável (paridade no admin), painel `Sheet` na carteira, clique na
  linha para os dois papéis, log/consulta com `carteiraId`, saldo do limite, campo novo em `/admin/usuarios`.

## Validação

- Sandbox Postgres 15: acesso (admin/parceiro dono/parceiro alheio/sem papel/anon/conta desativada), escopo do
  incidente na carteira (avulso e via processo), limite (contagem, mês em America/Sao_Paulo, concorrência, estorno),
  varredura FOR-221.
- Frontend: testes unitários (vitest) dos helpers novos; build; UI real da branch com Playwright (login admin) —
  abrir painel na carteira, conferir campos, paridade de `/admin/processos/$id`.
- Produção (humano aplica SQL; depois deploy do frontend/edge function): teste pós-aplicação.

## Dependências / limitações

- SQL depende de FOR-222/226/229/232/233 (em produção).
- Deploy da edge function e do frontend é via Lovable (humano). Aplicação do SQL é do humano.
- Estorno precisa de `SUPABASE_SERVICE_ROLE_KEY` no ambiente da edge function (padrão do Supabase); sem ela o estorno
  não acontece e o consumo fica contado (registrado no log da função).
