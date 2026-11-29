# Architecture: FOR-226 — grid com `p_carteira_id`, guard admin-ou-parceiro e merges que repontam itens

Base: `.claude/sessions/for-220-modulo-carteira/architecture.md` §3 (papéis), §5 (grid), §6 (merges). Este documento
detalha só a fase 3. Ajustes de implementação em relação ao texto de lá (sem mudar o comportamento decidido):
- `partes_passivas_*` continuam `language sql`, só com o guard trocado. O §3 previa convertê-las para plpgsql, mas a FOR-221
  criou depois o padrão de guard para função sql, e ele é o diff mínimo.
- `merge_legado_processo` e `merge_legado_incidente` só repontam se o real existir; sem isso, a FK faria falhar um merge que
  hoje passa.
- O sandbox é `sql/sandbox/for226_validate_local.sh` (o `for220_validate_local.sh` é o da FOR-222).

## 1. Antes / depois

| | Antes (prod 2026-11-28) | Depois |
|---|---|---|
| `buscar_processos_incidente` | 27 params; guard `assert_admin()` (FOR-221) | 28 params (`p_carteira_id uuid default null` no fim); guard `assert_admin_or_parceiro()` |
| `contar_processos_incidente` | 25 params; guard `assert_admin()` | 26 params; guard `assert_admin_or_parceiro()` |
| `partes_passivas_mais_comuns` / `_buscar` | `language sql`; guard `assert_admin()` | `language sql`; guard `assert_admin_or_parceiro()` |
| 4 `merge_legado_*` | apagam o legado; itens de carteira cairiam por cascade | copiam os itens para o real (`insert ... on conflict do nothing`) antes do `delete`; cumprimento→principal converte em avulsos; resto idêntico |
| `for221_backup.classificacao` | classes admin/worker/fechada/helper | + classe `admin_ou_parceiro` (as 4 funções acima) + 2 helpers novos |
| `for221_2_teste_pos_aplicacao.sql` | espera parceiro `forbidden` na grid; varre admin/worker | parceiro `ok` quando a classe nova existe; varre também `admin_ou_parceiro` |

```mermaid
flowchart LR
  subgraph RPC["RPCs (security definer, dono postgres)"]
    B["buscar_processos_incidente(..., p_carteira_id)"]
    C["contar_processos_incidente(..., p_carteira_id)"]
    PP["partes_passivas_mais_comuns / _buscar"]
  end
  G["assert_admin_or_parceiro()<br/>/* FOR-226 guard */"]
  A["_carteira_acesso(id)<br/>(FOR-222: dono ou is_admin)"]
  IDS["_carteira_incidente_ids(id) → uuid[]<br/>avulsos UNION incidentes do processo"]
  W["_where_processo_incidente (sem mudança)"]
  B --> G
  C --> G
  PP --> G
  B -- "p_carteira_id not null" --> A --> IDS
  C -- "p_carteira_id not null" --> A
  B --> W
  C --> W
  IDS -. "and i.id = any(%L::uuid[])" .-> B
```

## 2. Helpers novos (SQL 3)

```sql
public.assert_admin_or_parceiro() returns void   -- plpgsql stable security definer, search_path=public
  if not (coalesce(public.is_admin_or_parceiro(), false) or public.is_internal_call()) then
    raise exception 'forbidden' using errcode = '42501', hint = 'FOR-226: requer app_metadata.role = admin ou parceiro';
  -- EXECUTE só service_role (igual assert_admin/assert_admin_or_crawler)

public._carteira_incidente_ids(p_carteira_id uuid) returns uuid[]   -- sql stable security definer
  select coalesce(array_agg(x.id order by x.id), '{}') from (
    select ci.incidente_id from carteira_itens ci where ci.carteira_id = $1 and ci.tipo = 'incidente'
    union
    select i.id from carteira_itens ci join incidentes i on i.processo_id = ci.processo_id
     where ci.carteira_id = $1 and ci.tipo = 'processo') x
  -- EXECUTE só service_role. UNION dentro da CTE; nunca OR entre dois IN (memória FOR-189).
```

## 3. Grid (SQL 3)

Corpo = definição viva, com 3 mudanças e nada mais:
1. linha do guard: `perform public.assert_admin(); /* FOR-221 guard */` → `perform public.assert_admin_or_parceiro(); /* FOR-226 guard */`;
2. `declare` ganha `v_ids uuid[];`;
3. bloco novo, depois do filtro de segredo de justiça e antes da "janela recente" (buscar) / antes do `format` (contar):
   ```sql
   if p_carteira_id is not null then
     perform public._carteira_acesso(p_carteira_id);            -- dono ou admin; senão 'forbidden' 42501
     v_ids := public._carteira_incidente_ids(p_carteira_id);
     v_where := v_where || format(' and i.id = any(%L::uuid[])', v_ids);
   end if;
   ```
   Em `buscar`, o mesmo bloco também faz `v_ord := '(b.valor_acao + 0)'` (mesma ordem; o planner ordena as poucas
   linhas em vez de percorrer o índice de valor filtrando por id). Como fica **antes** do bloco da janela recente,
   que só sobrescreve `v_ord` com o mesmo valor, o resultado é o mesmo.

Com `p_carteira_id is null` nenhuma instrução nova roda: `v_where`, `v_ord` e o `format` final são os mesmos → SQL
gerado idêntico. Provado no sandbox comparando o texto gerado por cópias instrumentadas das versões viva e nova.

Assinatura: `drop function if exists <assinatura antiga>` + `create or replace function <assinatura nova>` na mesma
transação, e `revoke ... from public, anon` + `grant execute ... to authenticated, service_role`. `RETURNS TABLE`
idêntico. O frontend chama por parâmetros nomeados (PostgREST), então segue compatível sem mudança.

`partes_passivas_*`: `create or replace` com o mesmo texto vivo, trocando só a linha do guard (continuam `language sql`;
ver context.md "Decisões").

## 4. Merges (SQL 4)

`create or replace` com o texto vivo (guard `assert_admin_or_crawler` da FOR-221 mantido; mesma assinatura → ACL
preservada). Bloco novo antes do `delete` do legado. Revisado em 2026-11-29 (decisões do humano e do lead):

```sql
-- merge_legado_processo (só se o real existir), merge_legado_processo_para_cumprimento
insert into carteira_itens (carteira_id, tipo, processo_id, created_at)
select ci.carteira_id, 'processo', <real>, ci.created_at
  from carteira_itens ci where ci.tipo = 'processo' and ci.processo_id = <legado>
on conflict do nothing;          -- o item legado sai pelo cascade do delete
-- merge_legado_incidente (só se o real existir): o mesmo com incidente_id

-- merge_legado_cumprimento_para_principal: ANTES do update que move os incidentes
insert into carteira_itens (carteira_id, tipo, incidente_id, created_at)
select ci.carteira_id, 'incidente', i.id, ci.created_at
  from carteira_itens ci join incidentes i on i.processo_id = <atual>
 where ci.tipo = 'processo' and ci.processo_id = <atual>
on conflict do nothing;
delete from carteira_itens where tipo = 'processo' and processo_id = <atual>;
```

- **Sem 23505**: `insert ... on conflict do nothing` em vez de "dedupe + update". Se `carteira_adicionar` inserir o
  real na mesma carteira em paralelo, o insert do merge espera e não faz nada; o merge do crawler não falha.
- **`created_at`**: o item novo herda a data do item legado ("na carteira desde"); se o destino já existia, fica a dele.
- **Cumprimento → principal** (decisão do humano, 2026-11-29): o processo atual é real e vira cumprimento do
  principal. O item "processo inteiro" vira itens avulsos dos incidentes que estavam nele, e não "principal inteiro",
  que traria incidentes de outros cumprimentos. **Limite** (decisão do lead): é ação do sistema e ignora `max_itens`.
- Os merges de processo movem `incidentes` para o real antes do `delete`. Os itens `tipo='incidente'` desses incidentes
  não são afetados, porque o incidente continua existindo.

## 5. Segurança operacional do apply

- **Pré-requisitos** (aborta cedo, sem criar nada): `is_admin_or_parceiro()`, `is_internal_call()`, `_carteira_acesso(uuid)`, `carteira_itens`, `for221_backup.classificacao`.
- **Drift**: antes de recriar, compara `md5(prosrc)` de cada função com o valor capturado em prod **ou** com o desta
  versão (reaplicação). Qualquer outro texto (ex.: alteração pelo Lovable, mesmo mantendo os comentários) aborta em
  vez de sobrescrever.
- **PostgREST**: `notify pgrst, 'reload schema'` antes do `commit` do SQL 3 e no rollback dele (a assinatura muda;
  sem o reload, a RPC fica fora do cache até a próxima recarga). Mesmo padrão de `2026-11-28_filtro_segredo_justica_grid.sql`.
- **Backup**: `for221_backup.for226_funcoes(nome, assinatura, def, acl)`, gravado só na 1ª execução
  (`on conflict do nothing`); schema já sem acesso para anon/authenticated.
- **ROLLBACK** no cabeçalho de cada arquivo, entre marcadores `ROLLBACK-BEGIN`/`ROLLBACK-END`: recria as
  definições a partir do backup (exatas), refaz os grants, devolve a classificação e remove os helpers novos.
  O sandbox extrai e executa esse bloco do próprio cabeçalho.
- **Rollback da FOR-221 depois da FOR-226**: o `for221_9` procura as assinaturas antigas de buscar/contar e não as
  acha (pula). Ordem correta: rollback FOR-226 (4 → 3) antes do rollback da FOR-221. Documentado no cabeçalho.
- **Reexecução do `for221_1`**: já é bloqueada pela checagem de drift (funções da FOR-222 não classificadas). Mesmo
  assim, o check constraint ampliado e a classe nova não quebram a reexecução por si.

## 6. Compatibilidade com o teste da FOR-221 (`for221_2`)

- SQL 3 amplia `classificacao_classe_check` para incluir `admin_ou_parceiro`, marca as 4 funções com essa classe e
  registra `assert_admin_or_parceiro` (helper) e `_carteira_incidente_ids` (fechada).
- `for221_2`: (a) o cenário "parceiro · contar_processos_incidente" espera `ok` quando a classe `admin_ou_parceiro`
  existe e `forbidden` antes; (b) a varredura de guard inclui a classe nova, chamando como "sem papel" e "crawler"
  (os dois devem dar `forbidden`). Antes do SQL 3 o arquivo se comporta exatamente como hoje.

## 7. Teste pós-aplicação (`for220_3e4_teste_pos_aplicacao.sql`)

Um único `DO` terminando em `RAISE EXCEPTION` com o relatório. Chamadas leves: `contar(p_q => '00')` (vira
`and false`), `buscar(p_q => '00', p_limit => 1)`, `partes_passivas_mais_comuns(1)`, `partes_passivas_buscar('zzzz…', 1)`
(o `ilike` só sobre `partes` passivas — custo a medir; ver plan), merges só no catálogo (marcador + ACL). Carteira:
se houver alguma, usa a primeira por `ctid`/`limit 1` com claims do dono (parceiro) e de um uid alheio; se não
houver, pula e diz isso. Sem varrer `incidentes`/`andamentos`.

## 8. EXPLAIN (só leitura)

`EXPLAIN` sem `ANALYZE` em prod das queries dinâmicas geradas (texto montado localmente pela definição viva) para:
sem filtro; `fase='oc'`; ofício desde 2026-11-01; e o ramo carteira com array literal de 3 uuids aleatórios (tem de
usar `incidentes_pkey`).

## 9. Arquivos

- `sql/2026-11-28_for220_3_grid_p_carteira_id.sql` (novo)
- `sql/2026-11-28_for220_4_merges_repontam_carteira.sql` (novo)
- `sql/2026-11-28_for220_3e4_teste_pos_aplicacao.sql` (novo)
- `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql` (ajuste de compatibilidade)
- `sql/sandbox/for226_validate_local.sh` (novo, porta 54364)
- `sql/sandbox/for226_live_defs/*.sql` + `README.md` (definições vivas, md5 conferido)

## 10. Trade-offs e consequências

| Decisão | Alternativa | Por quê |
|---|---|---|
| Texto explícito das funções no SQL | injetar a partir de `pg_get_functiondef` na hora do apply (como a FOR-221) | O diff fica revisável no PR; o risco de drift é coberto pela checagem de md5 antes de recriar. |
| Helper `_carteira_incidente_ids` | CTE duplicada nas 2 RPCs | Uma fonte só para a regra "avulsos ∪ processo inteiro". |
| `v_ord = valor_acao + 0` no ramo carteira | deixar o planner escolher | Evita o plano "percorre o índice de valor filtrando por id" (mesmo problema medido na janela de ofício). |
| Backup em tabela | rollback com o texto inteiro no cabeçalho | Cabeçalho curto e rollback exato; mesmo padrão da FOR-221. |

Consequências: `drop`/`create` das 2 RPCs da grid troca o oid (o rollback da FOR-221 deixa de enxergá-las — ver §5).
Os merges ganham 2 statements com índice (`carteira_itens_processo_idx`/`_incidente_idx`).

---

## ✅ Verificação de Consistência

**Data**: 2026-11-28
**Status**: ⚠️ CORRIGIDO

### Checklist
- [x] context.md e architecture.md consistentes (mesmos arquivos, mesmas 4 funções do guard, mesma ordem de aplicação)
- [x] Conforme a especificação (FOR-220 architecture §3/§5/§6 e plan fase 3; issue FOR-226)
- [x] Conforme os padrões do projeto (SQL versionado com cabeçalho/ROLLBACK, transação única, sandbox local, teste pós-aplicação em `DO` + `RAISE EXCEPTION`, guard no padrão da FOR-221)
- [x] Valores e regras conferidos (dono ou admin; carteira vazia = 0; ramo nulo idêntico; sem mudar `RETURNS TABLE`)

### Correções aplicadas
- O §3 da FOR-220 previa `partes_passivas_*` em plpgsql. Mantidas em `sql` com o guard trocado (padrão da FOR-221, menor diff). Registrado nos dois documentos.
- O plan da FOR-220 pedia `EXPLAIN (ANALYZE, BUFFERS)`; o lead restringiu a `EXPLAIN` sem `ANALYZE`. Seguido o lead.

### Notas
- Nada aqui é decisão de produto nova. O parceiro na grid sem carteira vê a base inteira: já decidido na FOR-220 (§3).
