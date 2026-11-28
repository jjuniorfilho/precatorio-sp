-- =====================================================================================================
-- FOR-221 — ROLLBACK de sql/2026-11-28_for221_1_revoke_e_guards.sql
--
-- Volta EXATAMENTE ao estado anterior à FOR-221, a partir do backup gravado na 1ª aplicação:
--   * cada função de for221_backup.funcoes é recriada com a definição original (sem o guard);
--   * a ACL de cada função volta a ser a original (inclusive PUBLIC/anon onde havia — ou seja, o buraco
--     de segurança volta junto: use só se algo parou de funcionar e corrija em seguida);
--   * default privileges do role postgres voltam (PUBLIC global + anon no schema public);
--   * assert_admin, assert_admin_or_crawler e is_internal_call são removidas; is_admin e is_admin_or_crawler
--     são removidas SÓ se nada depender delas (se a FOR-222 já estiver aplicada, ficam — avisado por NOTICE).
-- O schema for221_backup é mantido (apague à mão depois: drop schema for221_backup cascade).
--
-- Quando usar: workers parados com "forbidden"/42501 que não se resolvem renovando o token, ou tela do
-- /admin quebrada. Rollback parcial de UMA função (mais cirúrgico) — exemplo:
--   grant execute on function public.<fn>(<args>) to authenticated;              -- só ACL
--   select def from for221_backup.funcoes where assinatura = '<fn>(<args>)';    -- e execute o texto
-- =====================================================================================================

begin;
set local role postgres;   -- objetos novos com dono postgres mesmo se o editor rodar como superusuário
set local lock_timeout = '15s';
set local statement_timeout = '120s';

do $for221_rb$
declare
  r        record;
  a        record;
  v_n      integer := 0;
begin
  if to_regclass('for221_backup.funcoes') is null then
    raise exception 'FOR-221 rollback: for221_backup.funcoes não existe — nada a restaurar';
  end if;

  for r in select b.*, to_regprocedure(b.assinatura) as fn
             from for221_backup.funcoes b
  loop
    if r.fn is null then
      raise notice 'FOR-221 rollback: % não existe mais — pulando', r.assinatura;
      continue;
    end if;

    -- definição original (só se mudou)
    if (select p.prosrc from pg_proc p where p.oid = r.fn) is distinct from r.prosrc then
      execute r.def;
    end if;

    -- ACL original
    execute format('revoke all on function %s from public, anon, authenticated, service_role', r.fn);
    if r.acl is null then
      execute format('grant execute on function %s to public', r.fn);   -- default = PUBLIC + dono
    else
      for a in select distinct x.grantee from aclexplode(r.acl) x
                where x.privilege_type = 'EXECUTE'
                  and x.grantee <> (select p.proowner from pg_proc p where p.oid = r.fn)
      loop
        execute format('grant execute on function %s to %s', r.fn,
                       case when a.grantee = 0 then 'public' else quote_ident(a.grantee::regrole::text) end);
      end loop;
    end if;
    v_n := v_n + 1;
  end loop;

  raise notice 'FOR-221 rollback: % funções restauradas', v_n;
end
$for221_rb$;

-- default privileges como antes
alter default privileges for role postgres grant execute on functions to public;
alter default privileges for role postgres in schema public grant execute on functions to anon;

drop function if exists public.assert_admin();
drop function if exists public.assert_admin_or_crawler();
drop function if exists public.is_internal_call();

do $for221_rb_helpers$
begin
  begin
    drop function if exists public.is_admin_or_crawler();
  exception when dependent_objects_still_exist then
    raise notice 'FOR-221 rollback: is_admin_or_crawler() mantida (há dependentes, ex.: FOR-222)';
  end;
  begin
    drop function if exists public.is_admin();
  exception when dependent_objects_still_exist then
    raise notice 'FOR-221 rollback: is_admin() mantida (há dependentes, ex.: FOR-222)';
  end;
end
$for221_rb_helpers$;

commit;

-- Conferência (o SQL Editor mostra só este resultado): esperado 0 linhas.
-- ACL comparada como conjunto (a ordem dos itens muda com revoke/grant; null = acldefault do dono).
select b.assinatura as diverge_do_backup
  from for221_backup.funcoes b
  join pg_proc p on p.oid = to_regprocedure(b.assinatura)
 where p.prosrc is distinct from b.prosrc
    or (select array_agg(x::text order by x::text) from unnest(coalesce(p.proacl, acldefault('f', p.proowner))) x)
       is distinct from
       (select array_agg(x::text order by x::text) from unnest(coalesce(b.acl, acldefault('f', p.proowner))) x);
