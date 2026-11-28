# Context: FOR-221 — RPCs `security definer` executáveis por `anon` (CPF da base inteira e escrita sem login)

> Modo frota AUTÔNOMO. Issue Linear: FOR-221 (Urgent). Bloqueia FOR-220 (Carteira); FOR-222 depende dos helpers
> `public.is_admin()` e `public.is_admin_or_crawler()` (nomes exatos).

## Problema (constatado em 2026-11-28, só metadados)

No banco de produção (projeto Lovable `56a5acbb…`, Postgres 17.6), **110 funções** do schema `public` têm dono
`postgres`. Destas, **88** são executáveis por `anon` (77 delas `security definer`) (via `PUBLIC` default e/ou grant explícito) — inclusive
`buscar_processos_incidente`, `buscar_processo_detalhe`, `lookup_precatorios_lote` (CPF/CNPJ completo do titular),
`precatorios_delete_fonte`/`precatorios_insert_lote` (escrita), `coleta_config_set_enabled`, `requeue_failed`,
`enqueue_crawler_job*`, `refresh_mv_*`, `*_tick`, `diag_*`. Nenhuma confere quem chama.
A chave `anon` é pública (está no bundle do site), então qualquer pessoa pode chamar `/rest/v1/rpc/<fn>`.

Causas: (a) default do Postgres `EXECUTE` para `PUBLIC`; (b) `pg_default_acl` do role `postgres` no schema
`public` concede `EXECUTE` a `anon, authenticated, service_role` para toda função nova.

Consultas usadas (evidência, reprodutíveis): ver `architecture.md` §Evidência.

## Meta

1. Nenhuma função de `public` executável por `anon`/`PUBLIC` (exceto as do `pg_trgm`, dono `supabase_admin`,
   que são funções de extensão puras — fora do escopo, documentado).
2. Funções que o `/admin` ou o worker chamam continuam abertas para `authenticated`, **com guard no início**:
   `admin` (app_metadata.role) ou `admin|crawler`. `service_role` (edge functions/server functions) passa sempre.
3. Funções chamadas só por `pg_cron`, triggers, outras funções ou manualmente no SQL Editor: sem `EXECUTE` para
   `anon`/`authenticated` (o dono `postgres` e o `service_role` mantêm).
4. Funções novas já nascem fechadas para `PUBLIC`/`anon` (`alter default privileges`).
5. Papel `crawler` no `app_metadata` do login `crawler@forjuris.com.br` (hoje nulo) — **o humano grava**; eu só
   entrego o comando.

## Quem chama o quê (resumo — inventário completo em architecture.md)

| Classe | Fonte da evidência | Nº funções |
|---|---|---|
| /admin (authenticated, role=admin) | `git grep rpc(` no frontend `origin/jjuniorfilho/precatorio-sp`: `src/lib/api/{processos,coleta,coleta-graficos,advogados}.ts`, só importados por rotas `admin.*` e componentes usados só nelas | 28 chamadas → 27 com guard `admin` (+ `buscar_incidentes_processo`, que o worker também usa) |
| worker (login `crawler@`) | `worker-crawler/src/**`, `worker-crawler/scripts/status-quadro.mjs` (`ADMIN_EMAIL=crawler@forjuris.com.br` em `.env`/`.env.mac`) | 27 com guard `admin\|crawler` (inclui `recalcula_qtd_partes_ativas`, chamada por trigger invoker) |
| edge/server functions (service_role) | `supabase/functions/*` e `src/integrations/supabase/client.server.ts` do frontend — **todas** usam `SUPABASE_SERVICE_ROLE_KEY` | `enqueue_crawler_job`, `obter_progresso_consulta_pagamento` |
| pg_cron (postgres) | `select jobname, command from cron.job` (15 jobs) | 8 funções diretas |
| triggers | `pg_depend` (pg_trigger) | 16 funções de trigger |
| internas/manuais (SQL Editor) | sem chamador em código; `diag_*`, `classify_all`, `lookup_precatorios_lote`… | cron+trigger+internas+manuais = 56 fechadas (9 já estavam) |

**Site público:** nenhuma rota pública chama RPC com `anon`. `src/lib/processo-detalhe-proxy.ts` e
`src/lib/consultas-pagamento.ts` são funções puras (sem RPC). A busca pública passa por edge functions com
`service_role`. **Mas** há um caminho indireto: `anon` insere em `leads` (policy `anon_insert_leads`) →
trigger `trg_leads_enfileira_crawler` → `enfileirar_processos_lead` → `enqueue_crawler_job`. O guard precisa
deixar passar chamadas aninhadas em trigger (senão o enfileiramento do lead público para silenciosamente, pois o
trigger engole o erro com `RAISE WARNING`). → solução: `is_internal_call()` (ver architecture).

Mesma coisa no sentido inverso: `trg_partes_qtd_*` são `SECURITY INVOKER` e chamam `recalcula_qtd_partes_ativas`
como o usuário que escreve em `partes` (worker = authenticated) → essa função **tem** de continuar executável por
`authenticated`.

## Estratégia (direcional)

- Helpers: `is_admin()`, `is_admin_or_crawler()` (claims), `is_internal_call()` (sem JWT = cron/SQL Editor, ou
  dentro de trigger), `assert_admin()`/`assert_admin_or_crawler()` (levantam `42501 forbidden`).
- Uma migration idempotente que: cria helpers; faz backup (definição + ACL) num schema não exposto
  `for221_backup`; injeta o guard (1 linha) a partir da definição **viva** (`pg_get_functiondef` lido no momento
  do apply); revoga `EXECUTE`; altera default privileges; e falha se existir função em `public` fora da
  classificação (drift).
- Rollback a partir do backup (definições + ACL exatas). Bloco de teste pós-apply (DO + RAISE EXCEPTION).
- Sandbox local (PG15) com definições vivas de um subconjunto representativo.

## Validação

- Sandbox: anon → `permission denied`/42501; admin OK; crawler OK na fila e 42501 na grid; parceiro 42501;
  service_role OK; cron (postgres, sem JWT) OK; insert anon em `leads` ainda enfileira; insert authenticated em
  `partes` ainda recalcula; triggers revogados ainda disparam.
- Pós-apply (humano): bloco de teste DO, `status-quadro.mjs`, `cron.job_run_details`, telas do /admin.

## Dependências e ordem crítica (runbook)

1. Gravar `role=crawler` no `crawler@` (humano). 2. Workers renovam token (auto-refresh ≤1h, ou restart).
3. Aplicar SQL. 4. Conferir. 5. Rollback se algo parar.

## Limitações / fora do escopo

- Tabelas: `processos/incidentes/partes/andamentos/cumprimentos/djen_depre` têm policy `TO authenticated USING (true)`
  → qualquer login lê CPF via REST direto na tabela. Hoje só há logins admin + crawler, então não há exposição
  atual, mas a FOR-220 (perfil `parceiro`) **precisa** tratar isso. Registrado como pendência.
- Default privileges de **tabelas** concedem `arwdDxtm` a `anon` (RLS segura hoje). Fora do escopo.
- Funções do `pg_trgm` (dono `supabase_admin`): não alteradas.
- Não altero o frontend nem o worker.

## Decisões tomadas no modo autônomo (sem freio)

- `is_admin()` também retorna `true` para `service_role` (edge functions chamam `enqueue_crawler_job`; `service_role`
  já ignora RLS, então não amplia nada). Documentado para a FOR-222.
- Guard em funções `language sql` = **primeira instrução `select public.assert_…();`** em vez de converter para
  plpgsql: funções sql `security definer` nunca são inlinadas (memória do projeto), então a instrução extra não
  muda o plano; plpgsql traria cache de plano genérico (risco de piorar `buscar_processos*`).

---

# Regras Críticas — Consulta Precatório SP

> ⚠️ Copiar este arquivo integralmente para todo context.md antes de iniciar qualquer feature.

---

## 🔴 Regras Não-Negociáveis

### 1. Multi-tenancy / Segurança de dados
- **NUNCA** expor CPF completo — sempre mascarar (`123.***.***-00`) *(única exceção aprovada: o painel do operador admin autenticado no lead avulso — ver "Exceções aprovadas" abaixo)*
- **NUNCA** expor dados de um lead para outro usuário
- **SEMPRE** usar RLS (Row Level Security) no Supabase para proteger tabelas de leads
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
