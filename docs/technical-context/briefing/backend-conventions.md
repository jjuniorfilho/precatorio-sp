# Convenções de Backend — Consulta Precatório SP

> Backend em Supabase (schema de `leads` e das tabelas do valor pago já conferido no banco real; `tokens`, `funnel_events` e `lead_status_history` abaixo seguem no formato original do MVP, sem diagnóstico do DDL vivo). Este documento define as convenções que devem ser
> seguidas na criação do schema, funções e integrações.
>
> **Lacuna conhecida:** as seções de schema abaixo cobrem só o domínio do MVP original (leads/tokens/funnel/valor pago). O domínio pós-MVP do épico FOR-68 (`incidentes`, `djen_depre`, `precatorios_cumprimentos`, `classify_processo`/`classify_incidentes` e todo o pipeline de classificação) é hoje a maior parte da lógica de negócio do produto e **não está documentado aqui** — só existe nos comentários das migrations em `sql/` e nos docs de sessão em `.claude/sessions/`. A seção "Convenções de engenharia" abaixo nasceu nesse domínio mas é genérica; o schema propriamente dito ainda precisa de um levantamento dedicado.

---

## Schema de banco de dados

### Tabela: `precatorios`
```sql
CREATE TABLE precatorios (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  processo_depre  TEXT NOT NULL,           -- ex: 0122089-09.2025.8.26.0500
  autos           TEXT,                    -- número de autos (pode ser igual ao depre)
  devedora        TEXT NOT NULL,           -- Fazenda SP, SPPREV, CBPM, IPESP, DER...
  saldo_depre     BIGINT NOT NULL DEFAULT 0,  -- em CENTAVOS
  natureza        TEXT NOT NULL,           -- "Alimentar" | "Outras"
  status          TEXT NOT NULL,           -- "Ativo" | "Sem saldo" | "Suspenso"
  suspenso        BOOLEAN NOT NULL DEFAULT false,
  data_protocolo  DATE,
  autor           TEXT,                    -- nome do credor (exibir mascarado)
  cpf_titular     TEXT,                    -- CPF sem máscara (11 dígitos)
  cnpj_titular    TEXT,                    -- CNPJ sem máscara (14 dígitos)
  updated_at      TIMESTAMPTZ DEFAULT NOW()
);

-- Índices para busca rápida
CREATE INDEX idx_precatorios_processo ON precatorios (processo_depre);
CREATE INDEX idx_precatorios_autos    ON precatorios (autos);
CREATE INDEX idx_precatorios_cpf      ON precatorios (cpf_titular);
CREATE INDEX idx_precatorios_cnpj     ON precatorios (cnpj_titular);
```

### Tabela: `leads`
> Schema **real do banco** (conferido por diagnóstico em 2026-09-28; o schema original do MVP era mais simples).
> Colunas de funil (`nivel_funil`, `etapa1..6_*`) NÃO são da tabela: vêm da view `leads_com_progresso`.
```sql
-- colunas (ordem real)
id                      UUID PRIMARY KEY DEFAULT gen_random_uuid()
nome                    TEXT                       -- nullable
email                   TEXT                       -- nullable desde o FOR-173 (lead avulso)
telefone                TEXT                       -- nullable
relacao                 TEXT CHECK (relacao IN ('titular','herdeiro','advogado'))  -- nullable desde o FOR-173
processo_depre          TEXT                       -- nullable; pode ser CSV de .0500 (a view leads_processos expande)
saldo_consultado        BIGINT NOT NULL DEFAULT 0  -- em CENTAVOS
devedora                TEXT
status_crm              TEXT NOT NULL DEFAULT 'novo' CHECK (status_crm IN ('novo','contatado','qualificado','interessado','proposta','negociacao','fechado','descartado'))
notas                   TEXT DEFAULT ''
token_email_validado    BOOLEAN NOT NULL DEFAULT false
token_telefone_validado BOOLEAN NOT NULL DEFAULT false
session_id              TEXT
utm_source, utm_medium, utm_campaign  TEXT
lgpd_consent            BOOLEAN NOT NULL DEFAULT false
lgpd_consent_at         TIMESTAMPTZ
created_at, updated_at  TIMESTAMPTZ DEFAULT NOW()  -- updated_at mantido pelo trigger leads_updated_at
intent                  TEXT CHECK (intent IN ('cessao','acordo','info'))
relatorio_enviado_at    TIMESTAMPTZ
verified_at             TIMESTAMPTZ
origem                  TEXT                       -- livre, sem CHECK (ver valores abaixo)
cnj                     TEXT
criado_por              UUID                       -- FOR-173: auth.users.id do admin que cadastrou o avulso (sem FK)
documento               TEXT CHECK (documento IS NULL OR documento ~ '^\d{11}(\d{3})?$')  -- FOR-173: CPF/CNPJ pesquisado, só dígitos (PII)
```
- **`origem`** (texto livre): `busca_em_formacao` | `monitorar` | `antecipacao` (gravadas por `capturar-lead-publico`) | **`avulso`** (FOR-173: cadastrado pelo operador; sem 2 canais validados; `lgpd_consent = false`). Lead do site = `origem IS DISTINCT FROM 'avulso'` (no PostgREST `.neq()` descarta NULL: usar `.or('origem.is.null,origem.neq.avulso')`).
- **Índices:** `idx_leads_created_at`, `idx_leads_email`, `idx_leads_intent`, `idx_leads_origem`, `idx_leads_status_crm` e o único parcial `uq_leads_avulso_processo_depre (processo_depre) WHERE origem = 'avulso'` (um avulso por DEPRE).
- **Triggers:** `leads_updated_at` e `trg_leads_enfileira_crawler` (FOR-169: enfileira no crawler cada `.0500` sem capa).
- **Views (só `service_role`, `security_invoker = true`):** `leads_com_progresso` (`l.*` + `nivel_funil` e `etapa1..6`, inferidas — FOR-170) e `leads_processos` (uma linha por lead × processo consultado; expõe `origem` desde o FOR-173). `criado_por` e `documento` ficam fora das views de propósito (coluna nova no meio de `l.*` exigiria `DROP VIEW`). **Cuidado ao recriar `leads_com_progresso`:** ela é `l.*`, então um `DROP` + `CREATE` puxaria `documento` (CPF/CNPJ) para a view automaticamente; ao recriá-la, liste as colunas explicitamente e deixe `documento` de fora.
- **FKs para `leads`** (conferidas no diagnóstico): `tokens`, `lead_status_history`, `lead_precatorios` e `comunicacoes_agendadas` com `ON DELETE CASCADE`; `funnel_events` com `ON DELETE SET NULL`.
- **Invariantes do avulso garantidas pelo banco:** `leads_avulso_sem_consent_check` (`origem='avulso'` ⇒ `lgpd_consent = false`) e `leads_avulso_um_depre_check` (`origem='avulso'` ⇒ `processo_depre` não nulo e sem vírgula).

### Tabelas do valor pago (portal TJSP "Pagamentos Precatórios")
- `pagamentos_consultas_log` (FOR-171): histórico das consultas (últimas 20 por processo; passos, resultado, etapa da falha). Escrita por RPC `registrar_consulta_pagamento`; leitura admin por `listar_consultas_pagamento`. `erro_categoria` (FOR-198, migration pendente de aplicação): `text` nullable, categoria do erro classificada no worker (ver `worker-crawler/src/erro-categoria.ts`).
- `pagamentos_consultas_progresso` (FOR-173): **progresso efêmero** da consulta em andamento — uma linha por `processo_depre` (`estado` na_fila|em_andamento|concluida|falha, `etapa` em andamento, `tentativa`/`max_tentativas`, `iniciada_em`, `atualizado_em`). Só o disparo `manual` grava. Escrita pelo worker (RPC `registrar_progresso_consulta_pagamento`); leitura só `service_role` (RPC `obter_progresso_consulta_pagamento`). Sem PII. Limpeza preguiçosa de 7 dias.

### Tabela: `tokens`
```sql
CREATE TABLE tokens (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id    UUID NOT NULL REFERENCES leads(id) ON DELETE CASCADE,
  canal      TEXT NOT NULL CHECK (canal IN ('email','whatsapp')),
  codigo     TEXT NOT NULL,               -- 6 dígitos
  expires_at TIMESTAMPTZ NOT NULL,        -- NOW() + 10 minutes
  usado      BOOLEAN NOT NULL DEFAULT false,
  tentativas INT NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
```

### Tabela: `funnel_events`
```sql
CREATE TABLE funnel_events (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id  TEXT NOT NULL,
  lead_id     UUID REFERENCES leads(id) ON DELETE SET NULL,
  event_type  TEXT NOT NULL,    -- ver enum abaixo
  context     JSONB DEFAULT '{}',  -- processo_id, saldo, user_agent, etc.
  created_at  TIMESTAMPTZ DEFAULT NOW()
);

-- event_type values:
-- busca_realizada | resultado_exibido | cadastro_iniciado
-- token_email_enviado | token_email_validado
-- token_whatsapp_enviado | token_whatsapp_validado | lead_completo

CREATE INDEX idx_funnel_session    ON funnel_events (session_id);
CREATE INDEX idx_funnel_event_type ON funnel_events (event_type);
CREATE INDEX idx_funnel_created_at ON funnel_events (created_at DESC);
```

### Tabela: `lead_status_history`
```sql
CREATE TABLE lead_status_history (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id         UUID NOT NULL REFERENCES leads(id) ON DELETE CASCADE,
  status_anterior TEXT,
  status_novo     TEXT NOT NULL,
  changed_by      TEXT,                   -- email do admin
  changed_at      TIMESTAMPTZ DEFAULT NOW()
);
```

---

## RLS Policies

```sql
-- precatorios: hoje (2026-11-28) é admin-only no banco ("admin_all_precatorios", role = 'admin'); o site público
-- lê os dados DEPRE pela edge function buscar-precatorio (service_role), nunca direto como anon.

-- Tabelas de dados do crawler (FOR-225): processos, incidentes, partes, andamentos, cumprimentos, djen_depre,
-- djen_advogados, djen_dias, djen_link_diag, eproc_pendentes, coleta_config, coleta_runs, classificacao_regras.
-- Só admin e worker (app_metadata.role = 'crawler') leem/escrevem direto; qualquer outro login (parceiro, sem papel)
-- vê 0 linhas e não escreve — parceiro lê só por RPC security definer (grid/carteira). Helper da FOR-221.
-- O "(select ...)" vira InitPlan (1x por statement), essencial em incidentes/andamentos.
-- ⚠ O worker só passa se o JWT dele tiver o claim 'crawler' (renovar token após mudar app_metadata).
-- Backup das policies anteriores: for225_backup.policies. SQL: sql/2026-11-28_for225_rls_admin_ou_crawler.sql.
CREATE POLICY "processos_admin_ou_crawler" ON processos AS PERMISSIVE FOR ALL TO authenticated
  USING ((select public.is_admin_or_crawler())) WITH CHECK ((select public.is_admin_or_crawler()));
-- (idem "<tabela>_admin_ou_crawler" nas outras 12)
-- NUNCA "FOR ALL TO authenticated USING (true)": qualquer login vira dono da tabela.

-- leads (real): INSERT anônimo só com consentimento; todo o resto só admin (app_metadata.role = 'admin')
ALTER TABLE leads ENABLE ROW LEVEL SECURITY;
CREATE POLICY "anon_insert_leads" ON leads FOR INSERT TO anon
  WITH CHECK (lgpd_consent = true AND origem IS DISTINCT FROM 'avulso' AND criado_por IS NULL
              AND documento IS NULL AND email IS NOT NULL AND relacao IS NOT NULL);
-- (endurecida no FOR-173: o anon tem GRANT INSERT na tabela inteira; sem isto poderia forjar origem='avulso'/documento/criado_por.
--  O cadastro do site envia email e relacao e nunca origem/criado_por/documento. `capturar-lead-publico` usa service_role.)
CREATE POLICY "leads_admin_only" ON leads FOR ALL TO authenticated
  USING (((auth.jwt() -> 'app_metadata') ->> 'role') = 'admin')
  WITH CHECK (((auth.jwt() -> 'app_metadata') ->> 'role') = 'admin');
-- O lead avulso (FOR-173) é inserido por server function com service_role (ignora RLS), nunca pelo anon.

-- tokens: service role only (sem acesso via anon)
ALTER TABLE tokens ENABLE ROW LEVEL SECURITY;
-- sem policy pública — acessar apenas via service role key

-- funnel_events: INSERT anon (tracking), SELECT autenticado (admin)
ALTER TABLE funnel_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY "anon_insert_funnel"
  ON funnel_events FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "admin_read_funnel"
  ON funnel_events FOR SELECT TO authenticated USING (true);
```

---

## Funções/RPCs: grants e guards (FOR-221)

Regra obrigatória em [critical-rules.md §1b](./critical-rules.md). Helpers (todos `stable`, `security definer`, `set search_path = public`):

| Helper | Verdadeiro quando | EXECUTE | Uso |
|---|---|---|---|
| `public.is_admin()` | `app_metadata.role = 'admin'` com conta ativa **ou** JWT `role = 'service_role'` | authenticated, service_role | RLS e RPC `SECURITY INVOKER` |
| `public.is_admin_or_crawler()` | `is_admin()` **ou** `app_metadata.role = 'crawler'` com conta ativa | authenticated, service_role | idem |
| `public.is_parceiro()` / `is_admin_or_parceiro()` | `app_metadata.role = 'parceiro'` com conta ativa (/ ou `is_admin()`) | authenticated, service_role | guard das `carteira_*` e da grid |
| `public._conta_desativada()` | `auth.users.banned_until > now()` para o `auth.uid()` (lookup por PK; sem `sub` → false) | service_role | só dentro dos helpers acima (FOR-232) |
| `public.is_internal_call()` | sem JWT (pg_cron, SQL Editor, conexão direta) **ou** dentro de trigger | service_role | só dentro dos `assert_*` — **NÃO usar em RLS** |
| `public.assert_admin()` / `assert_admin_or_crawler()` | falha com `raise 'forbidden'` (`42501`) se não for o papel nem chamada interna | service_role | guard de RPC |

- Em policy, prefira `(select public.is_admin())` — o subselect vira initplan (avaliado 1x por query, não por linha).
  Desde a FOR-232 o helper faz 1 lookup por PK em `auth.users` (só quando o claim daria acesso): com o initplan é 1x
  por tabela/cláusula por statement; **sem** o `(select …)` viraria por linha — nunca escreva a policy sem ele.
- "Conta ativa" = `banned_until` nulo ou no passado. O ban do Supabase Auth corta login/refresh; os helpers cortam o
  JWT já emitido no request seguinte (FOR-232). Chamada interna (cron, SQL Editor) e `service_role` não são afetadas.
- **Guard na 1ª linha** de toda RPC que um login chama. Como `authenticated` não executa os `assert_*`, a RPC com
  guard **tem** de ser `SECURITY DEFINER` + `set search_path = public`:
  ```sql
  -- plpgsql: logo após o 1º begin
  perform public.assert_admin(); /* FOR-221 guard */
  -- sql: como 1ª instrução do corpo
  select public.assert_admin(); /* FOR-221 guard */
  ```
  Não converta `sql` → `plpgsql` só para pôr o guard: muda o cache de plano (e `sql security definer` nunca é
  inlinada, então o `select` extra não altera o plano).
- Função só de cron/trigger/interna: `revoke execute ... from authenticated` (trigger não exige EXECUTE de quem dispara).
- Default privileges do role `postgres`: função nova nasce **sem** `PUBLIC`/`anon`, mas **com** `authenticated` — por
  isso o guard é obrigatório em RPC nova.
- Schema `for221_backup` (backup de definição/ACL + `classificacao` das RPCs `admin`/`worker`/`admin_ou_parceiro`) não é exposto pelo PostgREST.
- Conferência (varre todas as RPCs com guard e acusa guard ausente):
  [`sql/2026-11-28_for221_2_teste_pos_aplicacao.sql`](../../../sql/2026-11-28_for221_2_teste_pos_aplicacao.sql).

### MVs, tabelas sem RLS e sequências (FOR-229)

Regra em [critical-rules.md §1c](./critical-rules.md). Na mesma migration que cria o objeto em `public`:
`revoke all on <mv|tabela> from anon, authenticated;` e, em sequência, `revoke all ... from anon` + só
`usage, select` para `authenticated` quando um login insere na tabela. O /admin lê por RPC `security definer` com guard
(modelo: `public.resumo_descobertas_mv()` em
[`sql/2026-11-29_for229_2_fecha_leitura_nao_admin.sql`](../../../sql/2026-11-29_for229_2_fecha_leitura_nao_admin.sql)).
Conferência: [`sql/2026-11-29_for229_teste_pos_aplicacao.sql`](../../../sql/2026-11-29_for229_teste_pos_aplicacao.sql).

---

## Nomenclatura

| Tipo | Padrão | Exemplo |
|------|--------|---------|
| Tabelas | snake_case plural | `funnel_events`, `leads` |
| Colunas | snake_case | `status_crm`, `token_email_validado` |
| Índices | `idx_{tabela}_{coluna}`; únicos (parciais ou não): `uq_{tabela}_{descrição}` | `idx_leads_status_crm`, `uq_leads_avulso_processo_depre` |
| Policies | string descritiva | `"leads_admin_only"`, `"anon_insert_leads"` |
| Funções Supabase | snake_case | `get_funnel_stats()` |

---

## Convenções de engenharia (migrations, backfill, dados) — observadas entre sessões

> Estas convenções nasceram no domínio pós-MVP (`incidentes`, `djen_depre`,
> `classify_processo`/`classify_incidentes` — épico FOR-68), que **não** está
> documentado nas seções de schema acima. Elas são genéricas e valem para
> qualquer tabela/função do projeto, mas os exemplos concretos (DDL completo,
> RPCs, lógica de classificação) só existem nos arquivos de migration em `sql/`
> — ver especialmente `sql/2026-10-21_for202_*.sql` e `sql/2026-10-01_for189_*.sql`.

### Migrations SQL numeradas por data + captura ao vivo da definição anterior
- Nome do arquivo: `sql/AAAA-MM-DD_for<NNN>[sufixo]_descricao.sql` — data da
  sessão em que foi escrita (não da feature), um arquivo por etapa lógica
  quando a mudança tem mais de uma (ex.: `for202_cessao_credito_nullable.sql`,
  depois `for202_backfill_cessao_credito.sql`, depois `for202_rpcs_cessao_credito_enum.sql`).
- Antes de reescrever uma função/RPC existente, capturar a definição **atual
  em produção** via `pg_get_functiondef('nome_funcao'::regproc)` no SQL Editor
  — nunca confiar no arquivo `.sql` mais recente do repo como base de partida.
  Já houve drift confirmado entre repo e produção (FOR-201); desde então é
  hábito do projeto desconfiar do arquivo e reconferir contra o banco real.
- Ao mudar a assinatura de uma função (tipo/nome/ordem de parâmetro), fazer
  `DROP FUNCTION` explícito com a assinatura antiga **antes** do
  `CREATE OR REPLACE` — o Postgres não substitui uma função por assinatura
  incompatível silenciosamente; deixar as duas convivendo gera overload ambíguo.
- Validar a migration localmente antes de pedir aplicação ao humano: rodar
  num Postgres descartável (há `postgresql@15` via Homebrew na máquina) via
  script em `sql/sandbox/*.sh` que recria o schema mínimo necessário, aplica a
  migration e roda asserts. A aplicação real é sempre manual, pelo humano, no
  SQL Editor do Supabase (sem CLI de migration automática neste projeto).

### Backfill de correção em massa: função "tick" + pg_cron, não loop manual
- Padrão usado em `numero_depre` (jobid 17) e `cessao_credito` (FOR-202, jobid
  18): uma função `SECURITY DEFINER` processa um lote fixo por chamada, com
  cursor persistido numa tabela de estado, lock de advisory (nunca sobrepõe
  execução concorrente) e autodesligamento quando o lote retornado é menor
  que o solicitado (sinal de que acabou).
- `pg_cron` chama a função a cada minuto; nunca um loop/`DO` block único no
  SQL Editor — evita travar a sessão por horas (e arriscar timeout do
  cliente), é resumível se o cron pausar/a sessão cair, e deixa o progresso
  observável sem precisar manter uma sessão aberta.
- O recálculo é sempre feito "ao vivo" dentro do tick, contra o estado atual
  das fontes — nunca contra uma lista pré-materializada de uma medição
  anterior. Isso evita condição de corrida com o crawler de produção
  classificando a mesma linha em paralelo.
- Pausa/retomada manual via `UPDATE <tabela_estado> SET ativo = false/true`.

### Nullable tri-state como convenção de dados do projeto
- Quando um booleano representa o **resultado de uma verificação** (não um
  fato intrínseco do registro), `NULL` significa "nunca verificado" e
  `true`/`false` significam "verificado de verdade, com esse resultado".
  Nunca usar `false` como valor-padrão para "ainda não sei" — isso fica
  indistinguível de "verificado e é false". Esse erro já causou bug em
  produção (`classify_processo` fazia `COALESCE(resultado, false)`, apagando
  a distinção entre as duas situações).
- Precedentes: `djen_depre.acordo_homologado` (FOR-159/160),
  `incidentes.cessao_credito` (FOR-202). Ao adicionar um novo flag
  "verificável" num `classify_*`, seguir o mesmo padrão: coluna nullable, sem
  `DEFAULT`, e deixar o `NULL` subir naturalmente do cálculo (sem `COALESCE`
  para booleano) quando não há dado suficiente pra decidir.

---

## Padrão de acesso no frontend

```typescript
// Busca pública (anon key)
const { data } = await supabase
  .from('precatorios')
  .select('*')
  .eq('processo_depre', normalizedProcesso)
  .single()

// Admin (authenticated)
const { data } = await supabase
  .from('leads')
  .select('*')
  .order('created_at', { ascending: false })
  .range(offset, offset + limit - 1)
```
