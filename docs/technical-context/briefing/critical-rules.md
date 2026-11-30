# Regras Críticas — Consulta Precatório SP

> ⚠️ Copiar este arquivo integralmente para todo context.md antes de iniciar qualquer feature.

---

## 🔴 Regras Não-Negociáveis

### 1. Multi-tenancy / Segurança de dados
- **NUNCA** expor CPF completo — sempre mascarar (`123.***.***-00`) *(exceções aprovadas, e só elas: o painel do operador admin autenticado no lead avulso e o perfil `parceiro` na grid Processo × Incidente e nas carteiras — ver "Exceções aprovadas" e "Exceção aprovada (FOR-220)" abaixo)*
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
  `is_admin_or_crawler()` são executáveis por `authenticated`). Papéis vêm de `app_metadata.role` (`admin`, `crawler`,
  `parceiro`; `service_role` conta como admin). Função só de cron/trigger/interna: `revoke execute ... from authenticated`.
- **Ao recriar (`CREATE OR REPLACE`) qualquer uma das 54 RPCs com guard a partir de um arquivo antigo de `sql/`,
  inclua a linha do guard** — o `CREATE OR REPLACE` mantém o grant de `authenticated` e o guard some em silêncio.
  Guard de RPC de carteira (admin ou parceiro): `public._carteira_guard()` / `public.assert_admin_or_parceiro()`
  (classe `admin_ou_parceiro`, FOR-222/226).
  Lista: `for221_backup.classificacao` (classes `admin`/`worker`/`admin_ou_parceiro`). Conferência: `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql`
  (varre todas e acusa guard ausente).
- **Conta desativada corta na hora (FOR-232):** `is_admin()`, `is_parceiro()` e `is_admin_or_crawler()` negam quando
  `auth.users.banned_until > now()` para o `auth.uid()` (helper `public._conta_desativada()`, lookup por PK), além do
  claim do JWT. `is_admin_or_parceiro()`, os `assert_*` e `_carteira_guard()` herdam. Não reimplemente papel lendo
  só `auth.jwt() -> 'app_metadata'` em policy/RPC nova: use os helpers, senão a desativação vira janela de até ~1 h
  (validade do JWT). Desativar = ban do Supabase Auth (`ban_duration`); dados do usuário ficam guardados.
  **Fora do corte imediato (janela de até ~1 h, pendente):** (a) server functions do frontend que checam só o claim
  (`ensureAdmin` em `src/lib/*.functions.ts`) e depois agem como `service_role` — precisam conferir `banned_until`
  do `sub`; (b) policies antigas que comparam `auth.jwt() -> 'app_metadata' ->> 'role'` direto (tabelas do blog,
  `comunicacoes_agendadas`, `lead_precatorios`, `precatorios_pagamentos`, …) — migrar para `(select public.is_admin())`.

### 1c. MV, view e tabela sem RLS em `public` (FOR-229)
- Toda MV, tabela sem RLS ou view sem `security_invoker` criada em `public` leva na mesma migration
  `revoke all on <objeto> from anon, authenticated;` (MV não tem RLS; crons e RPCs `security definer` leem como dono).
- Sequência nova em `public`: nada para `anon`; `authenticated` só `usage, select`, e só se algum login insere na tabela.
- O /admin lê esses objetos por RPC `security definer` com guard (ex.: `resumo_descobertas_mv()`), nunca por
  `.from("mv_...")`. Ao recriar uma MV (`drop` + `create`), refaça o `revoke` **e o índice único** que o
  `refresh … concurrently` dos crons exige (sem ele o refresh falha em silêncio — FOR-228: `mv_advogado_carteira` ficou
  4 meses sem índice; o refresh fica num job só, `refresh-mv-advogado-carteira`).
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


## 🟠 Exceção aprovada (FOR-220 — decidida pelo humano em 2026-11-28)

**Regra 1 (CPF/CNPJ completo) — perfil `parceiro`:** o login com `app_metadata.role = 'parceiro'` (parceiro externo)
vê e **exporta** o CPF/CNPJ completo do titular na grid Processo × Incidente e nas carteiras dele.
- **Sem salvaguardas** (sem log de export, sem teto de linhas exportadas). É um risco LGPD conhecido e **aceito pelo
  responsável em 2026-11-28**. Não re-litigar; mudar exige nova decisão do humano.
- Limites que continuam valendo: só login autenticado com o papel (nunca `anon`, nunca RPC anônima, nunca em log);
  o parceiro não abre o detalhe do processo nem o resto do /admin (bloqueio no servidor: guards da §1b e RLS da
  FOR-225); vê só as carteiras dele (`carteira_*`: dono ou admin).
- Conta de parceiro desativada perde o acesso no próximo request (§1b, FOR-232).
- **Painel do incidente na carteira (FOR-235, decidido em 2026-11-30):** o parceiro abre a ficha completa de um
  incidente da carteira dele (andamentos, partes com advogados, requisitório DEPRE, log de consultas ao TJSP) por
  `carteira_incidente_detalhe` / `carteira_consultas_pagamento`, que devolvem **só aquele incidente** (nunca o processo
  nem os outros incidentes). Como o parceiro pode pôr qualquer incidente da grid na carteira, isso equivale a ler a ficha
  de qualquer incidente da base — **aceito pelo humano como produto**. Não "corrigir" restringindo sem nova decisão.
- **"Enriquecer precatório" (FOR-235):** o parceiro reconsulta o valor pago no portal do TJSP com teto mensal por login
  (`usuarios_limites.max_enriquecer_mes`, padrão 1000, `null` = ilimitado; o admin muda em /admin/usuarios; admin sem
  limite). Reserva no banco (`enriquecer_reservar`, com lock por usuário) antes de chamar o worker; falha do worker é
  estornada só pelo `service_role` (edge function `disparar-valor-pago`). Proteção do TJSP, só para o parceiro (o
  admin não passa por elas): tentativas no mês ≤ 2× o limite e no máximo 3 por minuto. A edge function
  `disparar-valor-pago` exige login (admin, ou parceiro com a carteira do DEPRE).

---

## ✅ Checklist antes de implementar qualquer endpoint

- [ ] Endpoint protegido por RLS ou autenticação admin?
- [ ] Input normalizado antes de query?
- [ ] Valores monetários em centavos?
- [ ] CPF/CNPJ mascarado nas respostas públicas?
- [ ] Evento registrado em `funnel_events`?
- [ ] Índice de banco necessário criado?
