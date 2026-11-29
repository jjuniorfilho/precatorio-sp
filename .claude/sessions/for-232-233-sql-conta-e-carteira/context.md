# Context: FOR-232 + FOR-233 (parte SQL) — desativação imediata de conta + carteira_obter / marcas por carteira

> Sub-issues da FOR-220 (Módulo Carteira). Esta sessão entrega SÓ o SQL (cortex-v1). As telas vão em PRs separados no
> repo frontend. Modo frota autônomo, até o PR aberto. Nada é aplicado em produção por este agente.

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
  Guard de RPC de carteira (admin ou parceiro): `public._carteira_guard()` / `public.assert_admin_or_parceiro()`
  (classe `admin_ou_parceiro`, FOR-222/226).
  Lista: `for221_backup.classificacao` (classes `admin`/`worker`/`admin_ou_parceiro`). Conferência: `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql`
  (varre todas e acusa guard ausente).

### 1c. MV, view e tabela sem RLS em `public` (FOR-229)
- Toda MV, tabela sem RLS ou view sem `security_invoker` criada em `public` leva na mesma migration
  `revoke all on <objeto> from anon, authenticated;` (MV não tem RLS; crons e RPCs `security definer` leem como dono).
- Sequência nova em `public`: nada para `anon`; `authenticated` só `usage, select`, e só se algum login insere na tabela.
- O /admin lê esses objetos por RPC `security definer` com guard (ex.: `resumo_descobertas_mv()`), nunca por
  `.from("mv_...")`. Ao recriar uma MV (`drop` + `create`), refaça o `revoke`.
- Conferência: `sql/2026-11-29_for229_teste_pos_aplicacao.sql` (acusa qualquer uma legível por `anon`/`authenticated`).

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

## Contexto específico

### Motivação
- **FOR-232** (decisão de 2026-11-29, comentário no Linear): o admin vai desativar contas em `/admin/usuarios`
  (`updateUserById(id, { ban_duration: "876000h" })`). O ban do Supabase só bloqueia login novo e renovação de sessão:
  um JWT já emitido vale até expirar (~1 h). Decisão de produto: **corte imediato**. Os helpers de papel passam a negar
  quando `auth.users.banned_until > now()` para o `auth.uid()`, além de conferir o claim.
- **FOR-233**: a tela da carteira de **outro** dono mostra "—" em "Na carteira desde", porque `carteira_marcas` filtra
  por `auth.uid()`. E a tela lista todas as carteiras para achar uma. Faltam: marcas por carteira (admin ou dono) e
  `carteira_obter`.

### Meta (o que sai neste PR)
1. SQL A (FOR-232): `is_admin`, `is_parceiro`, `is_admin_or_crawler` negam conta desativada; `is_admin_or_parceiro`
   e todos os `assert_*` herdam (chamam esses). Chamada interna (sem JWT / trigger) e `service_role` iguais.
2. SQL B (FOR-233): `carteira_obter(uuid)` e `carteira_marcas_de(uuid, uuid[])`, com a regra de acesso das `carteira_*`
   (dono ou admin; senão `forbidden`). `carteira_marcas(uuid[])` fica **intacta** (o frontend no ar chama ela).
3. Teste pós-aplicação único (DO que termina em RAISE EXCEPTION com relatório), leve.
4. Sandbox local `sql/sandbox/for232_233_validate_local.sh`.
5. Docs: `critical-rules.md` (exceção CPF/CNPJ completo do parceiro; regra de desativação imediata) e
   `backend-conventions.md` (helpers).
6. Contrato das funções + ordem de aplicação no `plan.md`.

### Restrições
- Helpers são usados em RLS de tabelas grandes (andamentos, incidentes) como `(select public.is_admin_or_crawler())`:
  tem de continuar InitPlan (1x por statement). Lookup em `auth.users` só por PK.
- Assinaturas, `SECURITY DEFINER`, `search_path`, `stable` e grants dos helpers preservados (`create or replace`).
- Seguro de aplicar ANTES do deploy do frontend: nada que o frontend no ar usa muda de assinatura/retorno.
- Repo público: commit/PR com texto neutro.
- O login do crawler não é desativável pela tela (a tela bloqueia), mas o helper aplica a regra a todos.

### Validação
- Sandbox descartável (Postgres 15 local) aplicando a cadeia real: FOR-221 → FOR-225 → FOR-222 → FOR-226 → FOR-229 →
  SQL A/B; testes FOR-221, FOR-225 e o novo com 0 falhas; EXPLAIN com InitPlan; contagem de chamadas do helper novo
  (pg_stat_user_functions) = 1 por statement; drift; idempotência; rollback extraído do cabeçalho; reaplicação.

### Decisões tomadas aqui (autônomo, sem freio)
- Nome novo `carteira_marcas_de(p_carteira_id, p_incidente_ids)` em vez de overload de `carteira_marcas`: elimina
  qualquer ambiguidade no PostgREST e não mexe nas checagens da FOR-229 (que comparam o md5 por `proname`).
- Parâmetro de `carteira_obter` é `p_carteira_id` (convenção das `carteira_*`), não `p_id`.
- Retorno de `carteira_obter` = mesmas colunas de `carteira_listar` (o frontend reusa o tipo `Carteira`; o dono é
  `owner_id`, rotulado no front como hoje). Sem e-mail: nenhuma RPC de carteira expõe e-mail.
- Usuário excluído de `auth.users` com token vivo NÃO é tratado (fora do escopo: a decisão é sobre ban).
