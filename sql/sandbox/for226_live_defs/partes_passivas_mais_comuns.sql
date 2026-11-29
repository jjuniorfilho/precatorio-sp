CREATE OR REPLACE FUNCTION public.partes_passivas_mais_comuns(p_limit integer DEFAULT 10)
 RETURNS TABLE(nome text, n_processos bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select public.assert_admin(); /* FOR-221 guard */

  select mv.nome, mv.n_processos
    from public.mv_partes_passivas_mais_comuns mv
   order by mv.n_processos desc
   limit greatest(p_limit, 1);
$function$
