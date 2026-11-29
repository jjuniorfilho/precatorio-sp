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
  delete from processos where id = p_legado_id;
end; $function$
