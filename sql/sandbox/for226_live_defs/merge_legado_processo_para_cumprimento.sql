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
  delete from processos where id = p_legado_processo_id;
end; $function$
