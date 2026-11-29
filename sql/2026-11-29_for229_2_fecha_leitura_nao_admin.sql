-- =====================================================================================================
-- FOR-229 (FOR-220 · Módulo Carteira) — SQL 2: leitura de MVs e tabelas de estado só pelo admin
-- =====================================================================================================
-- Por quê
--   Com o papel parceiro, "login" deixa de significar "admin". MV não tem RLS, então quem pode ler uma MV ou
--   tabela de estado é decidido só pelo GRANT. Este arquivo deixa essas leituras para o dono (postgres: crons e
--   RPCs security definer, que seguem funcionando) e o service_role; o /admin passa a ler por RPC com guard.
--
-- O QUE FAZ (uma transação; idempotente):
--   1. Pré-requisitos (FOR-221: assert_admin, for221_backup.classificacao).
--   2. Backup da ACL atual de cada objeto em for221_backup.for229_acl (só na 1ª execução).
--   3. RPC public.resumo_descobertas_mv() (admin; guard FOR-221) para o card de resumo do /admin/processos,
--      registrada na classificação da FOR-221 como 'admin'.
--   4. Privilégios:
--      mv_processos_agrupado, mv_advogado_carteira,
--      backfill_numero_depre_estado, backfill_valor_depre_estado  → revoke all de anon e authenticated
--      mv_resumo_descobertas                                       → anon: tudo; authenticated: tudo menos SELECT
--                                                                    (o SELECT sai no SQL 2b, depois do frontend)
--      sequências de public (hoje djen_advogados/djen_depre/djen_link_diag_id_seq) → anon: tudo; authenticated: UPDATE
--                                                                    (USAGE fica: insert do worker com login crawler)
--      service_role e postgres não mudam. Objeto ausente é pulado (notice).
--   5. Auto-checagem.
--
-- Ordem: FOR-221 → ESTE arquivo → deploy do frontend (src/lib/api/processos.ts: fetchResumoDescobertas passa a
--   chamar .rpc('resumo_descobertas_mv')) → sql/2026-11-29_for229_2b_fecha_mv_resumo_descobertas.sql.
-- Teste pós-aplicação: sql/2026-11-29_for229_teste_pos_aplicacao.sql e sql/2026-11-28_for221_2_teste_pos_aplicacao.sql.
-- Validação local: sql/sandbox/for229_validate_local.sh.
--
-- ROLLBACK (antes: voltar o frontend para .from('mv_resumo_descobertas') e rodar o rollback do 2b, se aplicado;
-- sem isso o card de resumo do /admin fica zerado). Copie as linhas entre os marcadores sem o prefixo "-- ":
-- ROLLBACK-BEGIN
-- begin;
-- set local role postgres;
-- set local lock_timeout = '15s';
-- do $for229_rb2$
-- declare
--   r   record;
--   v_n integer := 0;
-- begin
--   if to_regclass('for221_backup.for229_acl') is null then
--     raise exception 'FOR-229 rollback SQL 2: for221_backup.for229_acl não existe; nada a restaurar';
--   end if;
--   if exists (select 1 from for221_backup.for229_acl where to_regclass(objeto) is null) then
--     raise exception 'FOR-229 rollback SQL 2: objeto do backup não existe mais: %',
--       (select string_agg(objeto, ', ') from for221_backup.for229_acl where to_regclass(objeto) is null);
--   end if;
--   for r in select b.objeto, b.relkind, a.grantee::regrole::text as grantee, a.privilege_type, a.is_grantable
--              from for221_backup.for229_acl b
--              cross join lateral aclexplode(b.acl) a
--             where a.grantee in ('anon'::regrole, 'authenticated'::regrole)
--   loop
--     execute format('grant %s on %s %s to %I%s', r.privilege_type,
--                    case when r.relkind = 'S' then 'sequence' else 'table' end, r.objeto, r.grantee,
--                    case when r.is_grantable then ' with grant option' else '' end);
--     v_n := v_n + 1;
--   end loop;
--   if v_n = 0 then
--     raise exception 'FOR-229 rollback SQL 2: nenhum privilégio de anon/authenticated no backup; nada foi restaurado';
--   end if;
--   drop function if exists public.resumo_descobertas_mv();
--   delete from for221_backup.classificacao where nome = 'resumo_descobertas_mv';
--   raise notice 'FOR-229 rollback SQL 2: ok';
-- end
-- $for229_rb2$;
-- commit;
-- ROLLBACK-END
-- =====================================================================================================

begin;
set local role postgres;
set local lock_timeout = '15s';
set local statement_timeout = '60s';

-- ---------------------------------------------------------------------------------------------------
-- 1. Pré-requisitos
-- ---------------------------------------------------------------------------------------------------
do $for229_pre2$
begin
  if to_regprocedure('public.assert_admin()') is null or to_regclass('for221_backup.classificacao') is null then
    raise exception 'FOR-229: FOR-221 não aplicada (faltam assert_admin()/for221_backup.classificacao).'
      using errcode = 'P0001';
  end if;
  if to_regprocedure('public.resumo_descobertas_mv()') is not null
     and position('FOR-229' in (select prosrc from pg_proc where oid = to_regprocedure('public.resumo_descobertas_mv()'))) = 0 then
    raise exception 'FOR-229: já existe uma public.resumo_descobertas_mv() que não é desta issue. Reveja antes de aplicar; nada foi alterado.'
      using errcode = 'P0001';
  end if;
end
$for229_pre2$;

-- ---------------------------------------------------------------------------------------------------
-- 2. Backup das ACLs (só a 1ª execução grava)
-- ---------------------------------------------------------------------------------------------------
create table if not exists for221_backup.for229_acl (
  objeto    text primary key,
  relkind   "char" not null,
  acl       aclitem[],
  backup_em timestamptz not null default now()
);
revoke all on table for221_backup.for229_acl from public, anon, authenticated;

insert into for221_backup.for229_acl (objeto, relkind, acl)
select format('%I.%I', 'public', c.relname), c.relkind, c.relacl
  from pg_class c
 where c.relnamespace = 'public'::regnamespace
   and (c.relname in ('mv_processos_agrupado', 'mv_advogado_carteira', 'mv_resumo_descobertas',
                      'backfill_numero_depre_estado', 'backfill_valor_depre_estado')
        or c.relkind = 'S')
on conflict (objeto) do nothing;

-- ---------------------------------------------------------------------------------------------------
-- 3. RPC do resumo de descobertas (admin)
-- ---------------------------------------------------------------------------------------------------
do $for229_rpc$
begin
  if to_regclass('public.mv_resumo_descobertas') is null then
    raise exception 'FOR-229: public.mv_resumo_descobertas não existe. Drift; nada foi alterado.' using errcode = 'P0001';
  end if;
end
$for229_rpc$;

create or replace function public.resumo_descobertas_mv()
returns table (periodo text, dimensao text, chave text, n bigint)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  perform public.assert_admin(); /* FOR-221 guard */
  -- FOR-229: leitura do resumo de descobertas (MV com refresh por pg_cron) só para o admin
  return query
  select m.periodo, m.dimensao, m.chave, m.n
    from public.mv_resumo_descobertas m;
end;
$$;

revoke all on function public.resumo_descobertas_mv() from public, anon;
grant execute on function public.resumo_descobertas_mv() to authenticated, service_role;

insert into for221_backup.classificacao (nome, classe, motivo)
values ('resumo_descobertas_mv', 'admin', 'FOR-229: frontend src/lib/api/processos.ts (resumo de descobertas)')
on conflict (nome) do update set classe = excluded.classe, motivo = excluded.motivo;

-- ---------------------------------------------------------------------------------------------------
-- 4. Privilégios
-- ---------------------------------------------------------------------------------------------------
do $for229_revoke$
declare
  v_obj text;
begin
  foreach v_obj in array array['public.mv_processos_agrupado', 'public.mv_advogado_carteira',
                               'public.backfill_numero_depre_estado', 'public.backfill_valor_depre_estado'] loop
    if to_regclass(v_obj) is null then
      raise notice 'FOR-229: % não existe; pulado', v_obj;
      continue;
    end if;
    execute format('revoke all on table %s from anon, authenticated', v_obj);
  end loop;

  -- SELECT de authenticated fica até o SQL 2b (o /admin ainda lê direto até o deploy do frontend)
  execute 'revoke all on table public.mv_resumo_descobertas from anon';
  if has_table_privilege('authenticated', 'public.mv_resumo_descobertas', 'select') then
    execute 'revoke all on table public.mv_resumo_descobertas from authenticated';
    execute 'grant select on table public.mv_resumo_descobertas to authenticated';
  end if;

  -- todas as sequências de public (em 2026-11-29: as três djen_*_id_seq)
  for v_obj in select format('%I.%I', 'public', s.relname) from pg_class s
                where s.relnamespace = 'public'::regnamespace and s.relkind = 'S' loop
    execute format('revoke all on sequence %s from anon', v_obj);
    execute format('revoke update on sequence %s from authenticated', v_obj);
  end loop;
end
$for229_revoke$;

-- ---------------------------------------------------------------------------------------------------
-- 5. Auto-checagem
-- ---------------------------------------------------------------------------------------------------
do $for229_chk2$
declare
  v_obj  text;
  v_role text;
begin
  foreach v_obj in array array['public.mv_processos_agrupado', 'public.mv_advogado_carteira',
                               'public.backfill_numero_depre_estado', 'public.backfill_valor_depre_estado',
                               'public.mv_resumo_descobertas'] loop
    continue when to_regclass(v_obj) is null;
    foreach v_role in array array['anon', 'authenticated'] loop
      if has_table_privilege(v_role, v_obj, 'insert,update,delete,truncate,references,trigger')
         or exists (select 1 from aclexplode((select relacl from pg_class where oid = v_obj::regclass)) a
                     where a.grantee = v_role::regrole and a.privilege_type not in ('SELECT'))
         or (has_table_privilege(v_role, v_obj, 'select')
             and not (v_obj = 'public.mv_resumo_descobertas' and v_role = 'authenticated')) then
        raise exception 'FOR-229: % ainda tem privilégio para % ', v_obj, v_role;
      end if;
    end loop;
    if not has_table_privilege('service_role', v_obj, 'select') then
      raise exception 'FOR-229: service_role perdeu SELECT em %', v_obj;
    end if;
  end loop;
  for v_obj in select format('%I.%I', 'public', s.relname) from pg_class s
                where s.relnamespace = 'public'::regnamespace and s.relkind = 'S' loop
    if has_sequence_privilege('anon', v_obj, 'select,usage,update')
       or has_sequence_privilege('authenticated', v_obj, 'update')
       or (v_obj in ('public.djen_advogados_id_seq', 'public.djen_depre_id_seq', 'public.djen_link_diag_id_seq')
           and not has_sequence_privilege('authenticated', v_obj, 'usage')) then
      raise exception 'FOR-229: privilégios inesperados na sequência %', v_obj;
    end if;
  end loop;
  if has_function_privilege('anon', 'public.resumo_descobertas_mv()', 'execute')
     or not has_function_privilege('authenticated', 'public.resumo_descobertas_mv()', 'execute')
     or position('perform public.assert_admin(); /* FOR-221 guard */' in
                 (select prosrc from pg_proc where oid = 'public.resumo_descobertas_mv()'::regprocedure)) = 0
     or not exists (select 1 from for221_backup.classificacao where nome = 'resumo_descobertas_mv' and classe = 'admin') then
    raise exception 'FOR-229: resumo_descobertas_mv() sem guard, sem classificação ou com ACL inesperada';
  end if;
  raise notice 'FOR-229 SQL 2: ok';
end
$for229_chk2$;

commit;
