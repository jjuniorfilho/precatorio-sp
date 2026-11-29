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

  delete from processos where id = p_processo_atual_id;
end; $function$
