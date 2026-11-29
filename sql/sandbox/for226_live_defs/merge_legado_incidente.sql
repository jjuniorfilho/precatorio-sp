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
  delete from partes     where incidente_id = p_legado_id;
  delete from andamentos where incidente_id = p_legado_id;
  delete from incidentes where id = p_legado_id;
end; $function$
