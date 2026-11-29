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
--   3. create or replace dos 4 merges: texto vivo + (antes do delete) dedupe e update de carteira_itens.
--      Mesma assinatura → ACL e guard da FOR-221 preservados. Nada mais muda.
--      merge_legado_processo e merge_legado_incidente só repontam se o real existir (hoje eles não exigem isso;
--      sem a condição, a FK de carteira_itens faria o merge falhar). Se o real não existir, o cascade apaga o
--      item como antes.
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
      ('public.merge_legado_processo(uuid,uuid)',                       '39070ea38ec6add6964b2ad9e4621d02', 'b82320d011fc951a9d9ac0fc8cee65d0'),
      ('public.merge_legado_processo_para_cumprimento(uuid,uuid,uuid)', '34114f27bf9c58334701c4cbd5010d60', '82c8189fe96fd616f15da731a9c2a6f5'),
      ('public.merge_legado_cumprimento_para_principal(uuid,uuid)',     '6ac58c7897626c57f7522509a36e64d0', '48c21d7b615d35a7124896ffa608af40'),
      ('public.merge_legado_incidente(uuid,uuid)',                      '41da182065b1133c06c70746a31ad8d6', '9d776784a26a103d2fdf33edca5ef082')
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
  -- FOR-226: itens de carteira do processo legado passam para o real antes do delete (o cascade os apagaria em silêncio).
  -- Se o real já está na mesma carteira, o item legado só sai (dedupe).
  if exists (select 1 from processos where id = p_real_id) then
    delete from carteira_itens a using carteira_itens b
     where a.tipo = 'processo' and a.processo_id = p_legado_id
       and b.tipo = 'processo' and b.processo_id = p_real_id and b.carteira_id = a.carteira_id;
    update carteira_itens set processo_id = p_real_id where tipo = 'processo' and processo_id = p_legado_id;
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
  -- FOR-226: itens de carteira do processo legado passam para o real antes do delete (o cascade os apagaria em silêncio).
  -- Se o real já está na mesma carteira, o item legado só sai (dedupe).
  delete from carteira_itens a using carteira_itens b
   where a.tipo = 'processo' and a.processo_id = p_legado_processo_id
     and b.tipo = 'processo' and b.processo_id = p_real_processo_id and b.carteira_id = a.carteira_id;
  update carteira_itens set processo_id = p_real_processo_id where tipo = 'processo' and processo_id = p_legado_processo_id;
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

  -- coalesce: nunca sobrescreve um cumprimento_id que já existisse por outro motivo — só
  -- preenche quem estava NULL (heurística do legado, FOR-178/FOR-177d). Filtra pelo
  -- processo_id ORIGINAL (p_processo_atual_id) — por isso roda num único UPDATE, antes de
  -- qualquer outra coisa reatribuir esses incidentes.
  update incidentes
     set processo_id = p_processo_principal_id,
         cumprimento_id = coalesce(cumprimento_id, v_cumprimento_id)
   where processo_id = p_processo_atual_id;

  update partes set processo_id = p_processo_principal_id where processo_id = p_processo_atual_id;

  -- FOR-226: itens de carteira do processo legado passam para o real antes do delete (o cascade os apagaria em silêncio).
  -- Se o real já está na mesma carteira, o item legado só sai (dedupe).
  delete from carteira_itens a using carteira_itens b
   where a.tipo = 'processo' and a.processo_id = p_processo_atual_id
     and b.tipo = 'processo' and b.processo_id = p_processo_principal_id and b.carteira_id = a.carteira_id;
  update carteira_itens set processo_id = p_processo_principal_id where tipo = 'processo' and processo_id = p_processo_atual_id;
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
  -- FOR-226: itens de carteira do incidente legado passam para o real antes do delete (o cascade os apagaria em silêncio).
  -- Se o real já está na mesma carteira, o item legado só sai (dedupe).
  if exists (select 1 from incidentes where id = p_real_id) then
    delete from carteira_itens a using carteira_itens b
     where a.tipo = 'incidente' and a.incidente_id = p_legado_id
       and b.tipo = 'incidente' and b.incidente_id = p_real_id and b.carteira_id = a.carteira_id;
    update carteira_itens set incidente_id = p_real_id where tipo = 'incidente' and incidente_id = p_legado_id;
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
          or position('update carteira_itens set' in p.prosrc) = 0);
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
