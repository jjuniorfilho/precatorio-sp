# Context: FOR-229 — Carteira: data "na carteira desde" + fechar leitura não-admin sem RLS

## ⚠️ Regras Críticas do Projeto (Project Briefing)

# Regras Críticas — Consulta Precatório SP

> ⚠️ Copiar este arquivo integralmente para todo context.md antes de iniciar qualquer feature.

---

## 🔴 Regras Não-Negociáveis

### 1. Multi-tenancy / Segurança de dados
- **NUNCA** expor CPF completo — sempre mascarar (`123.***.***-00`) *(única exceção aprovada: o painel do operador admin autenticado no lead avulso — ver "Exceções aprovadas" abaixo)*
- **NUNCA** expor dados de um lead para outro usuário
- **SEMPRE** usar RLS (Row Level Security) no Supabase para proteger tabelas de leads
- Policy de tabela **nunca** `USING (true)` para `authenticated` (qualquer login, inclusive parceiro); usar `public.is_admin()`/`public.is_admin_or_crawler()` como `(select public.is_admin_or_crawler())` (FOR-225)
- Tabela `precatorios` é pública (dados DEPRE são públicos)
- Tabelas `leads`, `tokens`, `funnel_events` são privadas: leitura e alteração só admin. Exceção estreita: o `anon` pode apenas **inserir** em `leads` (cadastro do site, com `lgpd_consent = true`; a policy `anon_insert_leads` bloqueia `origem = 'avulso'`, `criado_por` e `documento`) e em `funnel_events` (tracking)

### 1b. Funções/RPCs no schema `public` (FOR-221)
- **NUNCA** dar `EXECUTE` a `anon`/`PUBLIC` em função de `public`. Desde a FOR-221 o default já nasce sem eles, mas
  função nova continua executável por **qualquer login** (`authenticated`) → toda RPC nova que um login chama
  **precisa** de guard na 1ª linha: plpgsql `perform public.assert_admin();` (ou `assert_admin_or_crawler()`),
  sql `select public.assert_admin();` como 1ª instrução. A RPC com esse guard tem de ser `SECURITY DEFINER` com
  `set search_path = public` (os `assert_*` não são executáveis por `authenticated`); em RPC `SECURITY INVOKER` use
  `if not public.is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;` (`is_admin()`/
  `is_admin_or_crawler()` são executáveis por `authenticated`). Papéis vêm de `app_metadata.role` (`admin`, `crawler`;
  `service_role` conta como admin). Função só de cron/trigger/interna: `revoke execute ... from authenticated`.
- **Ao recriar (`CREATE OR REPLACE`) qualquer uma das 54 RPCs com guard a partir de um arquivo antigo de `sql/`,
  inclua a linha do guard** — o `CREATE OR REPLACE` mantém o grant de `authenticated` e o guard some em silêncio.
  Lista: `for221_backup.classificacao` (classe `admin`/`worker`). Conferência: `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql`
  (varre todas e acusa guard ausente).

### 2. Busca tolerante a formato
- **SEMPRE** normalizar input antes de buscar: remover `.`, `-`, `/`, espaços
- Aceitar processo com e sem pontuação: `0122089-09.2025.8.26.0500` = `01220890920258260500`
- Aceitar CPF com e sem máscara: `123.456.789-00` = `12345678900`
- Aceitar CNPJ com e sem máscara

### 3. Valores monetários
- **SEMPRE** armazenar saldo em **centavos** (integer) no banco
- **SEMPRE** exibir como `R$ X.XXX,XX` usando `Intl.NumberFormat('pt-BR')`
- Nunca usar `float` para valores monetários

### 4. Fluxo de captura de lead
- Lead do site só é completo após validar **dois canais**: e-mail E WhatsApp *(exceção aprovada: lead avulso — ver "Exceções aprovadas" abaixo)*
- Token expira em 10 minutos
- Limite de 3 tentativas por token antes de bloquear 30 min
- Registrar cada etapa em `funnel_events` para analytics

### 5. Performance
- Busca de precatório: < 2 segundos (índice por processo_depre, autos, cpf_titular, cnpj_titular)
- Base com ~200K registros — indexar corretamente
- Cache de consultas frequentes no Supabase

---

## 🟡 Convenções Obrigatórias

### Nomenclatura de tabelas (snake_case)
```
precatorios         — base DEPRE importada
leads               — leads do site (2 canais validados), leads só com e-mail (`capturar-lead-publico`) e leads avulsos (`origem = 'avulso'`, cadastrados pelo operador)
tokens              — tokens OTP gerados
funnel_events       — eventos do funil (busca, cadastro, token, etc.)
lead_status_history — histórico de mudança de CRM status
```

### Enums de status CRM
```
novo → contatado → qualificado → interessado → proposta → negociacao → fechado | descartado
```

### Tipos de relação do lead
```
titular | herdeiro | advogado   (opcional: NULL em lead avulso e em lead só com e-mail)
```

### Canais de token
```
email | whatsapp
```

### Etapas do funil (funnel_events.event_type)
```
busca_realizada
resultado_exibido
cadastro_iniciado
token_email_enviado
token_email_validado
token_whatsapp_enviado
token_whatsapp_validado
lead_completo
```

---

## 🟠 Exceções aprovadas (FOR-172 / FOR-173 — decididas pelo humano em 2026-09-28)

O **lead avulso** é um lead cadastrado pelo operador no admin (`/admin/leads` → "Novo lead avulso"), sem passar pelo fluxo público. Ele abre duas exceções **conscientes e limitadas**. Fora delas, as regras 1 e 4 continuam valendo integralmente.

1. **Regra 4 (2 canais validados):** lead avulso **não** valida e-mail nem WhatsApp. Ele é sempre identificado por `leads.origem = 'avulso'` e:
   - fica **fora das métricas do funil público** (filtro `origem IS DISTINCT FROM 'avulso'`; `funnel_events` não recebe eventos dele);
   - tem `lgpd_consent = false` (não há consentimento do titular) → **nenhuma comunicação automática pode partir dele** (relatório, e-mail de andamentos, WhatsApp);
   - `email`, `telefone`, `nome` e `relacao` são opcionais (NULL quando o operador não digitou).
2. **Regra 1 (CPF completo):** o admin **autenticado** (server function com `requireSupabaseAuth` + `ensureAdmin` + `service_role`) vê o titular do DEPRE sem máscara no painel do lead avulso. **Nunca** via `anon`, **nunca** em log, **nunca** em RPC anônima. O CPF/CNPJ pesquisado é guardado em `leads.documento` (só dígitos; PII protegida por `leads_admin_only`).

---

## ✅ Checklist antes de implementar qualquer endpoint

- [ ] Endpoint protegido por RLS ou autenticação admin?
- [ ] Input normalizado antes de query?
- [ ] Valores monetários em centavos?
- [ ] CPF/CNPJ mascarado nas respostas públicas?
- [ ] Evento registrado em `funnel_events`?
- [ ] Índice de banco necessário criado?

---

## Contexto Específico da Feature

Sub-issue da FOR-220 (Módulo Carteira). Repo **cortex-v1**, só SQL. Pré-requisito do primeiro login de parceiro.
Modo: frota autônoma. Freios: produto, arquitetura nova, irreversível/produção, achado de segurança novo (só no
relatório ao lead; o repo é público).

### Motivação
1. A tela da carteira (fase 7 da FOR-220) mostra "Na carteira desde" (decisão de 2026-11-29 no topo da FASE 6 do
   `for-220-modulo-carteira/plan.md`). A data é `carteira_itens.created_at`, que já existe, mas `carteira_marcas`
   não a devolve e `carteira_mover_item` mantém a data da carteira de origem.
2. O parceiro é um login `authenticated`. Tudo de `public` que não passa por RLS (MV, tabela sem RLS, sequência) e
   ainda tem privilégio para `authenticated` fica ao alcance dele pela REST. Antes do primeiro parceiro, isso fica
   restrito ao admin (via RPC com guard) ou a ninguém (só `service_role`/`postgres`).

### Meta
**A. Data "na carteira desde"** (`sql/2026-11-29_for229_1_carteira_data.sql`)
- `carteira_marcas(uuid[])` ganha `adicionado_em timestamptz` (última coluna). Uma linha por incidente × carteira.
  Coberto como avulso e via processo na mesma carteira → vale a data mais antiga, e `tipo` é o do item mais antigo
  (empate: `incidente`). Mudar o `RETURNS TABLE` exige `drop` + `create` + grants (`authenticated, service_role`).
- `carteira_mover_item`: ramo "movido" grava `created_at = now()`; "já existia no destino" não muda o destino.
- Parte das definições vivas (md5 do `prosrc` conferido; drift aborta sem sobrescrever), backup em
  `for221_backup.for229_funcoes`, ROLLBACK no cabeçalho.

**B. Fechar o que não tem RLS** (`sql/2026-11-29_for229_2_fecha_leitura_nao_admin.sql` e `..._2b_...sql`)
- Inventário (catálogo de produção, 2026-11-29): ver architecture.md §3.
- Ninguém autenticado lê direto `mv_processos_agrupado`, `mv_advogado_carteira`, `backfill_numero_depre_estado`,
  `backfill_valor_depre_estado` → revoke no arquivo 2.
- O /admin lê `mv_resumo_descobertas` direto (`frontend src/lib/api/processos.ts:144`) → RPC nova
  `resumo_descobertas_mv()` com `assert_admin()` (classe `admin`) no arquivo 2; o revoke da leitura direta fica no
  arquivo 2b, aplicado depois que o frontend trocar a chamada.
- Sequências `djen_*_id_seq`: o worker pode inserir como `authenticated` (login crawler), então `USAGE` fica;
  saem `UPDATE` (setval) de `authenticated` e tudo de `anon`.

**C. Testes**: `sql/2026-11-29_for229_teste_pos_aplicacao.sql` (DO que termina em RAISE EXCEPTION) e
`sql/sandbox/for229_validate_local.sh` (porta 54365).

### Validação
Sandbox local com os arquivos reais da FOR-221 (modo sandbox), FOR-222 SQL 1 e 2 e os novos; md5 das duas funções
conferido contra produção. Produção: só leitura de catálogo. O SQL não é aplicado por agente.

### Dependências
FOR-221, FOR-222, FOR-225, FOR-226 e o hotfix de anon já aplicados. Frontend: troca de
`.from("mv_resumo_descobertas")` por `.rpc("resumo_descobertas_mv")` (fora deste repo) antes do 2b. A fase 7 da
FOR-220 consome `adicionado_em`.

### Limitações
- Não altera default privileges do schema (decisão arquitetural; fora do escopo). O teste pós-aplicação passa a
  acusar qualquer MV/tabela sem RLS legível por `anon`/`authenticated`, para pegar regressão.
- Ao mover, o item perde a data original (decisão de produto de 2026-11-29: "desde quando está NESTA carteira").
