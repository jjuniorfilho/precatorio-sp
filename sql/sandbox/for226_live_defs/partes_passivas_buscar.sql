CREATE OR REPLACE FUNCTION public.partes_passivas_buscar(p_q text, p_limit integer DEFAULT 20)
 RETURNS TABLE(nome text, n_processos bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select public.assert_admin(); /* FOR-221 guard */

  select pp.nome, count(distinct pp.processo_id) as n_processos
    from partes pp
    join processos p on p.id = pp.processo_id
   where pp.papel = 'passiva' and pp.nome is not null and p.flag_sp
     and (p_q is null or pp.nome ilike '%'||p_q||'%')
   group by pp.nome
   order by n_processos desc
   limit greatest(p_limit, 1);
$function$
