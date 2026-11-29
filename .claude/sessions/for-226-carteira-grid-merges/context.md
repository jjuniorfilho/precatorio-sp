# Context: FOR-226 — Carteira: grid com `p_carteira_id`, acesso do parceiro à grid e merges que repontam itens

Sub-issue da FOR-220 (Módulo Carteira), fase 3 do plano (`.claude/sessions/for-220-modulo-carteira/plan.md`).
Repo: cortex-v1 (só SQL + sandbox). Modo frota autônomo; para no PR aberto. O SQL **não** é aplicado por agente.

## Motivação
A FOR-222 criou as tabelas e as RPCs `carteira_*`. Falta ligar a carteira à grid Processo × Incidente:
- a tela `/admin/carteiras/$id` vai reusar a mesma grid, filtrada pelos incidentes da carteira;
- o papel `parceiro` precisa executar a grid, o contador e os dois combos de ente devedor (hoje só admin, pelo guard da FOR-221);
- os merges de legado apagam processo/incidente antigo; com FK `on delete cascade`, um item de carteira sumiria em silêncio.

## Meta
1. `buscar_processos_incidente` e `contar_processos_incidente` aceitam `p_carteira_id uuid default null` (último parâmetro).
   - Com carteira: só os incidentes da carteira (avulsos ∪ todos os incidentes dos processos inteiros), resolvidos **na consulta** (incidente criado depois entra sozinho). Checa dono-ou-admin; senão `forbidden` (42501).
   - Sem carteira: SQL dinâmico gerado **byte a byte igual** ao de hoje.
2. O guard dessas 2 e de `partes_passivas_mais_comuns`/`partes_passivas_buscar` passa a aceitar admin **ou** parceiro, via novo `public.assert_admin_or_parceiro()` (mesmo padrão dos `assert_*` da FOR-221, respeita `is_internal_call()`).
3. Os 4 `merge_legado_*` repontam (com dedupe) os itens de carteira para o processo/incidente real antes do `delete`.
4. O teste pós-aplicação da FOR-221 (`for221_2`) continua passando depois deste SQL.

## Estado de produção (2026-11-28)
- FOR-221 aplicada (guards `/* FOR-221 guard */`, `for221_backup.classificacao`).
- FOR-225 aplicada.
- **FOR-222 aplicada** (SQL 1 e 2): `carteiras`, `carteira_itens` (0 linhas), `usuarios_limites`, `is_parceiro()`, `is_admin_or_parceiro()`, `_carteira_acesso(uuid)` etc.
- Postgres 17.6 em prod; sandbox em 15 (Homebrew).

## Estratégia
- Partir das definições **vivas** (capturadas com md5 conferido contra prod em `sql/sandbox/for226_live_defs/`), nunca dos arquivos antigos de `sql/`.
- SQL 3: transação única; checa pré-requisitos e drift (md5 do `prosrc` vivo) antes de mexer; backup das definições vivas em `for221_backup.for226_funcoes` (1ª execução); `drop` da assinatura antiga + `create` + grants; nova classe `admin_ou_parceiro` em `for221_backup.classificacao`.
- SQL 4: `create or replace` dos 4 merges (mesma assinatura; ACL e guard da FOR-221 preservados) com o dedupe + `update carteira_itens`.
- Ajuste do `for221_2` para reconhecer a classe nova (e o parceiro passar a ter `ok` na grid).
- Teste pós-aplicação próprio (`for220_3e4_teste_pos_aplicacao.sql`) e sandbox `for226_validate_local.sh`.
- EXPLAIN (sem ANALYZE) em prod das queries geradas, só leitura.

## Validação
Sandbox local (porta 54364) com cenários: ramo nulo idêntico (texto gerado + resultado), carteira (avulsos ∪ processo, incidente novo, sem duplicata, filtros, vazia), papéis (parceiro dono/alheio, admin, crawler, sem papel, anon), merges (repontar, dedupe, nada órfão, cascade), `for221_2` passando, idempotência e rollback.

## Dependências
FOR-221 e FOR-222 (SQL 1 e 2) aplicadas. Ordem: FOR-222 SQL 1 → 2 → este SQL 3 → SQL 4.

## Limitações / fora de escopo
- Frontend (`p_carteira_id` em `processos.ts`, telas de carteira): fases 6/7.
- Não aplicar nada em produção; não chamar RPC em produção.
- `_where_processo_incidente` não muda.

## Decisões tomadas neste início (dentro da arquitetura da FOR-220)
- **`partes_passivas_*` continuam `language sql`**: a arquitetura §3 previa convertê-las para plpgsql porque, na época, não existia guard para função sql. A FOR-221 introduziu o padrão `select public.assert_X(); /* guard */` como 1ª instrução de função sql (já validado em prod). Trocar só a linha do guard é a mudança mínima; a semântica é a mesma. Não é decisão nova, é a forma de menor risco de cumprir o §3.
- **Helper `_carteira_incidente_ids(uuid)`**: a CTE de ids do §5 vira um helper interno (security definer, sem EXECUTE para anon/authenticated) usado pelas 2 RPCs, para não duplicar o SQL.
- **Ordenação dentro da carteira**: no ramo carteira, `v_ord := '(b.valor_acao + 0)'` (mesma ordem; o banco não tenta percorrer o índice de valor filtrando por id). Só no ramo carteira; o ramo nulo não muda.
- **Checagem de acesso** reusa `_carteira_acesso(uuid)` da FOR-222 (dono ou `is_admin()`, que inclui `service_role`; carteira inexistente também é `forbidden`).
- **`merge_legado_incidente`**: só reponta se o incidente real existir (o merge hoje não exige o real; sem essa condição, a FK passaria a fazer o merge falhar). Se não existir, o cascade apaga o item como antes.
