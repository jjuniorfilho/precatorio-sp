-- =====================================================================================================
-- FOR-226 (FOR-220 · Módulo Carteira) — SQL 4 de 4: merges de legado repontam os itens de carteira
-- =====================================================================================================
-- Por quê
--   merge_legado_processo, merge_legado_processo_para_cumprimento e merge_legado_cumprimento_para_principal movem
--   os incidentes para o processo real e APAGAM o processo antigo; merge_legado_incidente apaga o incidente legado.
--   carteira_itens tem FK on delete cascade: sem isto, o item da carteira que apontava para o id antigo sumiria em
--   silêncio. Especificação: .claude/sessions/for-220-modulo-carteira/architecture.md §6.
--
-- O QUE FAZ (uma transação; idempotente):
--   1. Pré-requisitos (carteira_itens da FOR-222; assert_admin_or_crawler da FOR-221) e drift (md5 do corpo de
--      cada merge igual ao capturado em 2026-11-28 ou ao desta versão, numa reaplicação).
--   2. Backup das definições vivas em for221_backup.for226_funcoes (só na 1ª execução).
--   3. create or replace dos 4 merges: texto vivo + bloco de carteira antes do delete; nada mais muda (mesma
--      assinatura → ACL e guard da FOR-221 preservados).
--      - merge_legado_processo, _processo_para_cumprimento e _incidente: os itens do legado ganham uma cópia com o
--        id real (insert ... select ... on conflict do nothing) e o item legado sai pelo cascade do delete. Se o
--        real já está na mesma carteira (inclusive inserido em paralelo por carteira_adicionar), fica o item do
--        destino: o merge nunca falha por 23505. created_at do item legado é mantido no item novo.
--      - merge_legado_processo e merge_legado_incidente só copiam se o real existir (hoje eles não exigem isso;
--        sem a condição, a FK faria o merge falhar). Sem real, o item sai pelo cascade, como antes.
--      - merge_legado_cumprimento_para_principal: o processo atual é real e vira cumprimento do principal. O item
--        "processo inteiro" dele é CONVERTIDO em itens avulsos dos incidentes que estavam nele (capturados antes
--        de o merge movê-los), e o item processo sai. Não vira "principal inteiro", que traria incidentes de outros
--        cumprimentos (decisão de produto de 2026-11-29). A conversão é ação do sistema e NÃO passa pelo limite
--        max_itens do dono: o merge do crawler não pode falhar por limite comercial.
--   4. Auto-checagem.
--
-- Ordem: FOR-222 SQL 1 → SQL 2 → FOR-226 SQL 3 → ESTE arquivo → testes pós-aplicação
--   (sql/2026-11-28_for220_3e4_teste_pos_aplicacao.sql e sql/2026-11-28_for221_2_teste_pos_aplicacao.sql).
-- Validação local: sql/sandbox/for226_validate_local.sh.
--
-- ROLLBACK (antes do rollback do SQL 3). Copie as linhas entre os marcadores sem o prefixo "-- ":
-- ROLLBACK-BEGIN
-- begin;
-- set local role postgres;
-- set local lock_timeout = '15s';
-- do $for226_rb4$
-- declare
--   r record;
-- begin
--   if to_regclass('for221_backup.for226_funcoes') is null then
--     raise exception 'FOR-226 rollback: for221_backup.for226_funcoes não existe; nada a restaurar';
--   end if;
--   for r in select * from for221_backup.for226_funcoes where nome like 'merge_legado%' loop
--     execute r.def;   -- mesma assinatura: create or replace mantém a ACL
--   end loop;
--   raise notice 'FOR-226 rollback SQL 4: ok';
-- end
-- $for226_rb4$;
-- commit;
-- ROLLBACK-END
-- =====================================================================================================

begin;
set local role postgres;
set local lock_timeout = '15s';
set local statement_timeout = '120s';

-- ---------------------------------------------------------------------------------------------------
-- 1. Pré-requisitos e drift
-- ---------------------------------------------------------------------------------------------------
do $for226_pre4$
declare
  r    record;
  v_fn regprocedure;
begin
  if to_regclass('public.carteira_itens') is null then
    raise exception 'FOR-226: public.carteira_itens não existe. Aplique a FOR-222 (sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql) antes.'
      using errcode = 'P0001';
  end if;
  if to_regprocedure('public.assert_admin_or_crawler()') is null then
    raise exception 'FOR-226: FOR-221 não aplicada (falta assert_admin_or_crawler()).' using errcode = 'P0001';
  end if;
  for r in select * from (values
      ('public.merge_legado_processo(uuid,uuid)',                       '39070ea38ec6add6964b2ad9e4621d02', 'b7db52a3dc0a09b9584a7b794ccf81e2'),
      ('public.merge_legado_processo_para_cumprimento(uuid,uuid,uuid)', '34114f27bf9c58334701c4cbd5010d60', 'af99d97a6f89af4f14e6497e85328e82'),
      ('public.merge_legado_cumprimento_para_principal(uuid,uuid)',     '6ac58c7897626c57f7522509a36e64d0', '61b69aeb6ba14b568d501077357e9796'),
      ('public.merge_legado_incidente(uuid,uuid)',                      '41da182065b1133c06c70746a31ad8d6', '7805ae3959349551db1fcc9cf6c950c4')
    ) as t(fn, md5_vivo, md5_novo)
  loop
    v_fn := to_regprocedure(r.fn);
    if v_fn is null then
      raise exception 'FOR-226: % não existe. Drift; nada foi alterado.', r.fn using errcode = 'P0001';
    end if;
    -- o corpo tem de ser o vivo de 2026-11-28 ou o desta versão (reaplicação); qualquer outro aborta
    if (select md5(prosrc) from pg_proc where oid = v_fn) not in (r.md5_vivo, r.md5_novo) then
      raise exception 'FOR-226: % mudou desde 2026-11-28 (md5 do corpo diferente do vivo e desta versão). Reveja antes de aplicar; nada foi alterado.', r.fn
        using errcode = 'P0001';
    end if;
  end loop;
end
$for226_pre4$;

-- ---------------------------------------------------------------------------------------------------
-- 2. Backup (mesma tabela do SQL 3; só a 1ª execução grava)
-- ---------------------------------------------------------------------------------------------------
create table if not exists for221_backup.for226_funcoes (
  assinatura text primary key,
  nome       text not null,
  def        text not null,
  prosrc     text not null,
  acl        aclitem[],
  backup_em  timestamptz not null default now()
);
revoke all on table for221_backup.for226_funcoes from public, anon, authenticated;

insert into for221_backup.for226_funcoes (assinatura, nome, def, prosrc, acl)
select 'public.' || p.proname || '(' || coalesce((select string_agg(format_type(t, null), ',' order by o)
                                                  from unnest(p.proargtypes::oid[]) with ordinality u(t, o)), '') || ')',
       p.proname, pg_get_functiondef(p.oid), p.prosrc, p.proacl
  from pg_proc p
 where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
   and p.proname in ('merge_legado_processo', 'merge_legado_processo_para_cumprimento',
                     'merge_legado_cumprimento_para_principal', 'merge_legado_incidente')
   and position('FOR-226' in p.prosrc) = 0
on conflict (assinatura) do nothing;

-- snapshot da ACL para a auto-checagem (create or replace não pode mexer nela)
create temp table for226_acl_antes on commit drop as
  select p.oid, p.proacl::text as acl from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname like 'merge_legado%';

-- ---------------------------------------------------------------------------------------------------
-- 3. Merges (texto vivo + bloco FOR-226 antes do delete)
-- ---------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.merge_legado_processo(p_legado_id uuid, p_real_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.assert_admin_or_crawler(); /* FOR-221 guard */
  if p_legado_id = p_real_id then return; end if;
  if not exists (
    select 1 from processos where id = p_legado_id and processo_codigo like 'LEGADO-%'
  ) then
    return;
  end if;
  update incidentes set processo_id = p_real_id where processo_id = p_legado_id;
  update partes     set processo_id = p_real_id where processo_id = p_legado_id;
  if exists (select 1 from processos where id = p_real_id) then   -- FOR-226: sem real, o item sai pelo cascade (como antes)
    -- FOR-226: os itens de carteira do processo legado passam para o real antes do delete (o cascade os apagaria).
    -- insert ... on conflict do nothing: se o real já está na mesma carteira (inclusive inserido em paralelo), fica o
    -- item do destino; nunca levanta 23505. O item legado sai pelo cascade do delete abaixo. created_at do legado é
    -- mantido no item novo ("na carteira desde").
    insert into carteira_itens (carteira_id, tipo, processo_id, created_at)
    select ci.carteira_id, 'processo', p_real_id, ci.created_at
      from carteira_itens ci
     where ci.tipo = 'processo' and ci.processo_id = p_legado_id
    on conflict do nothing;
  end if;
  delete from processos where id = p_legado_id;
end; $function$;

CREATE OR REPLACE FUNCTION public.merge_legado_processo_para_cumprimento(p_legado_processo_id uuid, p_real_processo_id uuid, p_real_cumprimento_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.assert_admin_or_crawler(); /* FOR-221 guard */
  if p_legado_processo_id = p_real_processo_id then return; end if;

  if not exists (
    select 1 from processos where id = p_legado_processo_id and processo_codigo like 'LEGADO-%'
  ) then
    return;
  end if;

  if not exists (
    select 1 from cumprimentos where id = p_real_cumprimento_id and processo_id = p_real_processo_id
  ) then
    raise exception 'merge_legado_processo_para_cumprimento: cumprimento % não pertence ao processo %',
      p_real_cumprimento_id, p_real_processo_id;
  end if;

  update incidentes
     set processo_id = p_real_processo_id,
         cumprimento_id = coalesce(cumprimento_id, p_real_cumprimento_id)
   where processo_id = p_legado_processo_id;
  update partes       set processo_id = p_real_processo_id where processo_id = p_legado_processo_id;
  update cumprimentos set processo_id = p_real_processo_id where processo_id = p_legado_processo_id;
  -- FOR-226: os itens de carteira do processo legado passam para o real antes do delete (o cascade os apagaria).
  -- insert ... on conflict do nothing: se o real já está na mesma carteira (inclusive inserido em paralelo), fica o
  -- item do destino; nunca levanta 23505. O item legado sai pelo cascade do delete abaixo. created_at do legado é
  -- mantido no item novo ("na carteira desde").
  insert into carteira_itens (carteira_id, tipo, processo_id, created_at)
  select ci.carteira_id, 'processo', p_real_processo_id, ci.created_at
    from carteira_itens ci
   where ci.tipo = 'processo' and ci.processo_id = p_legado_processo_id
  on conflict do nothing;
  delete from processos where id = p_legado_processo_id;
end; $function$;

CREATE OR REPLACE FUNCTION public.merge_legado_cumprimento_para_principal(p_processo_atual_id uuid, p_processo_principal_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_cumprimento_id uuid;
begin
  perform public.assert_admin_or_crawler(); /* FOR-221 guard */
  if p_processo_atual_id = p_processo_principal_id then return; end if;

  if not exists (select 1 from processos where id = p_processo_atual_id) then
    return; -- já reconciliado (idempotência) ou id inválido — no-op, nunca erro
  end if;

  if not exists (select 1 from processos where id = p_processo_principal_id) then
    raise exception 'merge_legado_cumprimento_para_principal: processo principal % não existe',
      p_processo_principal_id;
  end if;

  -- o antigo "processo" vira cumprimento de verdade do novo root. on conflict por
  -- processo_codigo (UNIQUE em cumprimentos): no-op funcional se esta RPC for chamada 2x antes
  -- do delete abaixo completar em alguma corrida improvável — mantém o mesmo processo_id.
  -- Roda ANTES do update de incidentes: v_cumprimento_id precisa estar pronto pro backfill de
  -- incidentes.cumprimento_id logo abaixo.
  insert into cumprimentos (processo_id, processo_codigo, cnj, cnj_normalizado)
  select p_processo_principal_id, processo_codigo, cnj, cnj_normalizado
    from processos where id = p_processo_atual_id
  on conflict (processo_codigo) do update set processo_id = excluded.processo_id
  returning id into v_cumprimento_id;

  update cumprimentos set processo_id = p_processo_principal_id where processo_id = p_processo_atual_id;

  -- FOR-226: aqui o processo atual é REAL e vira cumprimento do principal. Um item "processo inteiro" dele NÃO vira
  -- "principal inteiro" (traria incidentes de outros cumprimentos que o usuário nunca escolheu): é convertido em
  -- itens avulsos dos incidentes que estão no processo atual AGORA (antes do update abaixo movê-los), e o item
  -- processo sai. on conflict do nothing: avulso já existente fica como está (nunca 23505). Ação do sistema: NÃO
  -- passa pelo limite max_itens do dono (o merge do crawler não pode falhar por limite). created_at do item
  -- processo é mantido nos avulsos novos.
  insert into carteira_itens (carteira_id, tipo, incidente_id, created_at)
  select ci.carteira_id, 'incidente', i.id, ci.created_at
    from carteira_itens ci
    join incidentes i on i.processo_id = p_processo_atual_id
   where ci.tipo = 'processo' and ci.processo_id = p_processo_atual_id
  on conflict do nothing;
  delete from carteira_itens where tipo = 'processo' and processo_id = p_processo_atual_id;

  -- coalesce: nunca sobrescreve um cumprimento_id que já existisse por outro motivo — só
  -- preenche quem estava NULL (heurística do legado, FOR-178/FOR-177d). Filtra pelo
  -- processo_id ORIGINAL (p_processo_atual_id) — por isso roda num único UPDATE, antes de
  -- qualquer outra coisa reatribuir esses incidentes.
  update incidentes
     set processo_id = p_processo_principal_id,
         cumprimento_id = coalesce(cumprimento_id, v_cumprimento_id)
   where processo_id = p_processo_atual_id;

  update partes set processo_id = p_processo_principal_id where processo_id = p_processo_atual_id;

  delete from processos where id = p_processo_atual_id;
end; $function$;

CREATE OR REPLACE FUNCTION public.merge_legado_incidente(p_legado_id uuid, p_real_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.assert_admin_or_crawler(); /* FOR-221 guard */
  if p_legado_id = p_real_id then return; end if;
  if not exists (
    select 1 from incidentes where id = p_legado_id and processo_codigo like 'LEGADO-%'
  ) then
    return;
  end if;
  -- FOR-226: os itens de carteira do incidente legado passam para o real antes do delete (o cascade os apagaria).
  -- on conflict do nothing: se o real já está na mesma carteira, fica o item do destino (nunca 23505). O item
  -- legado sai pelo cascade do delete abaixo. Sem real, o item sai pelo cascade (como antes). created_at mantido.
  if exists (select 1 from incidentes where id = p_real_id) then
    insert into carteira_itens (carteira_id, tipo, incidente_id, created_at)
    select ci.carteira_id, 'incidente', p_real_id, ci.created_at
      from carteira_itens ci
     where ci.tipo = 'incidente' and ci.incidente_id = p_legado_id
    on conflict do nothing;
  end if;
  delete from partes     where incidente_id = p_legado_id;
  delete from andamentos where incidente_id = p_legado_id;
  delete from incidentes where id = p_legado_id;
end; $function$;

-- ---------------------------------------------------------------------------------------------------
-- 4. Auto-checagem
-- ---------------------------------------------------------------------------------------------------
do $for226_check4$
declare
  v_txt text;
begin
  select string_agg(p.oid::regprocedure::text, ', ') into v_txt
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname like 'merge_legado%'
     and (position('perform public.assert_admin_or_crawler(); /* FOR-221 guard */' in p.prosrc) = 0
          or position('FOR-226' in p.prosrc) = 0
          or position('insert into carteira_itens' in p.prosrc) = 0);
  if v_txt is not null then raise exception 'FOR-226 check: guard FOR-221 ou bloco de carteira ausente em: %', v_txt; end if;

  select string_agg(a.oid::regprocedure::text, ', ') into v_txt
    from for226_acl_antes a join pg_proc p on p.oid = a.oid
   where p.proacl::text is distinct from a.acl;
  if v_txt is not null then raise exception 'FOR-226 check: ACL mudou em: %', v_txt; end if;

  if (select count(*) from pg_proc where pronamespace = 'public'::regnamespace and proname like 'merge_legado%') <> 4 then
    raise exception 'FOR-226 check: esperado 4 merge_legado_*';
  end if;
  raise notice 'FOR-226 SQL 4: ok';
end
$for226_check4$;

commit;
