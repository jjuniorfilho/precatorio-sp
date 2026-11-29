-- =====================================================================================================
-- FOR-229 (FOR-220 · Módulo Carteira) — SQL 2b: resumo de descobertas só pela RPC
-- =====================================================================================================
-- APLICAR SÓ DEPOIS do deploy do frontend em que fetchResumoDescobertas (src/lib/api/processos.ts) chama
-- .rpc('resumo_descobertas_mv') em vez de .from('mv_resumo_descobertas'). Antes disso, o card de resumo do
-- /admin/processos fica zerado (o código atual devolve zeros quando a leitura falha).
--
-- O QUE FAZ: revoke de SELECT em public.mv_resumo_descobertas para authenticated (anon já sai no SQL 2).
-- Pré-requisito: SQL 2 (sql/2026-11-29_for229_2_fecha_leitura_nao_admin.sql). Idempotente.
--
-- ROLLBACK. Copie as linhas entre os marcadores sem o prefixo "-- ":
-- ROLLBACK-BEGIN
-- begin;
-- set local role postgres;
-- grant select on table public.mv_resumo_descobertas to authenticated;
-- commit;
-- ROLLBACK-END
-- =====================================================================================================

begin;
set local role postgres;
set local lock_timeout = '15s';

do $for229_pre2b$
begin
  if to_regprocedure('public.resumo_descobertas_mv()') is null
     or not exists (select 1 from for221_backup.classificacao where nome = 'resumo_descobertas_mv') then
    raise exception 'FOR-229: SQL 2 não aplicado (falta public.resumo_descobertas_mv()). Aplique sql/2026-11-29_for229_2_fecha_leitura_nao_admin.sql e faça o deploy do frontend antes.'
      using errcode = 'P0001';
  end if;
end
$for229_pre2b$;

revoke all on table public.mv_resumo_descobertas from anon, authenticated;

do $for229_chk2b$
begin
  if has_table_privilege('authenticated', 'public.mv_resumo_descobertas', 'select')
     or has_table_privilege('anon', 'public.mv_resumo_descobertas', 'select')
     or not has_table_privilege('service_role', 'public.mv_resumo_descobertas', 'select') then
    raise exception 'FOR-229: privilégios inesperados em mv_resumo_descobertas depois do 2b';
  end if;
  raise notice 'FOR-229 SQL 2b: ok';
end
$for229_chk2b$;

commit;
