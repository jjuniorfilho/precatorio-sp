-- Marca PERMANENTE de processo em segredo de justiça: tabela processos_segredo_justica (1 linha por CNJ).
--
-- Por quê: o filtro "Segredo de justiça" da grade (2026-11-28_filtro_segredo_justica_grid_fix.sql) procurava os jobs
-- 'segredo_justica' em crawler_queue a cada busca. Medido em 28/11 depois de aplicar: 'sim' sozinho = statement
-- timeout (8,2 s); 'sim' + em cumprimento = 4,9 s no contador (61.346 incidentes). A fila é grande e não tem índice
-- que sirva. Uma tabela estreita com PK resolve, e a marca deixa de depender do histórico da fila (que pode ser limpo).
--
-- O que este arquivo faz (tudo em uma transação):
--   1) cria processos_segredo_justica (processo_codigo PK, detectado_em) com RLS ligado e sem policy (só funções
--      security definer leem);
--   2) gatilho em crawler_queue: job que termina em 'segredo_justica' grava o CNJ na tabela (idempotente);
--   3) backfill com os jobs 'segredo_justica' que já existem;
--   4) buscar/contar_processos_incidente e enfileira_sem_titular_tick passam a consultar a tabela.
-- Mesmas assinaturas; CREATE OR REPLACE; GRANTs preservados.
--
-- ROLLBACK: reaplicar 2026-11-28_filtro_segredo_justica_grid_fix.sql e
--   2026-11-28_enfileira_sem_titular_quarentena_segredo.sql; depois
--   drop trigger if exists crawler_queue_segredo_justica on crawler_queue;
--   drop function if exists public.tg_crawler_queue_segredo_justica();
--   drop table if exists public.processos_segredo_justica;

begin;

-- 1) tabela
create table if not exists public.processos_segredo_justica (
  processo_codigo text primary key,          -- CNJ com pontuação, igual a crawler_queue.processo_codigo / incidentes.numero_depre
  detectado_em timestamptz not null default now()
);
alter table public.processos_segredo_justica enable row level security;
revoke all on public.processos_segredo_justica from anon, authenticated;

-- 2) gatilho
create or replace function public.tg_crawler_queue_segredo_justica()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.status = 'segredo_justica' and new.processo_codigo is not null then
    insert into processos_segredo_justica (processo_codigo) values (new.processo_codigo)
    on conflict (processo_codigo) do nothing;
  end if;
  return new;
end;
$$;

drop trigger if exists crawler_queue_segredo_justica on public.crawler_queue;
create trigger crawler_queue_segredo_justica
  after insert or update of status on public.crawler_queue
  for each row when (new.status = 'segredo_justica')
  execute function public.tg_crawler_queue_segredo_justica();

-- 3) backfill (o SQL Editor não tem o corte de 8 s da API)
insert into public.processos_segredo_justica (processo_codigo, detectado_em)
select processo_codigo, min(updated_at)
  from public.crawler_queue
 where status = 'segredo_justica' and processo_codigo is not null
 group by processo_codigo
on conflict (processo_codigo) do nothing;

-- 4a) grade: troca a subconsulta em crawler_queue pela tabela (só o trecho do filtro muda; o resto é o fix aplicado)
do $do$
declare
  v_fn text;
  v_def text;
  v_old_sim text := $o$and i.numero_depre in (select sj.processo_codigo from crawler_queue sj where sj.status = 'segredo_justica')$o$;
  v_new_sim text := $o$and i.numero_depre in (select sj.processo_codigo from processos_segredo_justica sj)$o$;
  v_old_nao text := $o$and (i.numero_depre is null or i.numero_depre not in (select sj.processo_codigo from crawler_queue sj where sj.status = 'segredo_justica' and sj.processo_codigo is not null))$o$;
  v_new_nao text := $o$and not exists (select 1 from processos_segredo_justica sj where sj.processo_codigo = i.numero_depre)$o$;
begin
  foreach v_fn in array array['buscar_processos_incidente', 'contar_processos_incidente'] loop
    select pg_get_functiondef(p.oid) into strict v_def
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = v_fn;
    if position(v_old_sim in v_def) = 0 or position(v_old_nao in v_def) = 0 then
      raise exception '%: trecho do filtro não encontrado (a versão viva não é a do fix de 28/11). Nada aplicado.', v_fn;
    end if;
    execute replace(replace(v_def, v_old_sim, v_new_sim), v_old_nao, v_new_nao);
  end loop;
end
$do$;

-- 4b) enfileirador: ficha restrita nunca mais entra (agora pela tabela, não pelo histórico da fila)
create or replace function public.enfileira_sem_titular_tick()
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_teto int := 150000;                 -- só adiciona se a fila backfill pendente estiver abaixo disso
  v_lote int := 2000;                   -- máximo de jobs por tick
  v_quarentena_dias int := 14;          -- não re-enfileira quem já teve job recente
  v_corte timestamptz := '2026-10-26 12:10+00';  -- deploy do #50 (ver versão original)
  v_pend int;
  v_n int := 0;
begin
  if not pg_try_advisory_lock(hashtext('enfileira_sem_titular')) then
    return 0; -- tick anterior ainda rodando
  end if;

  begin
    select count(*) into v_pend from crawler_queue where status = 'pendente' and origem = 'backfill';
    if v_pend < v_teto then
      select count(*) into v_n from (
        select public.enqueue_crawler_job_forcado(a.cnj, 'backfill')
          from (
            select d.cnj
              from djen_depre d
             where d.titular_nome is null
               and d.cnj is not null
               and not exists (select 1 from processos_segredo_justica s where s.processo_codigo = d.cnj)
               and not exists (
                     select 1 from crawler_queue q
                      where q.processo_codigo = d.cnj
                        and (q.status in ('pendente','processando')
                             or (q.updated_at > now() - make_interval(days => v_quarentena_dias)
                                 and (q.status <> 'ok' or q.updated_at >= v_corte))))
             order by d.id
             limit v_lote
          ) a
      ) t;
    end if;
  exception when others then
    perform pg_advisory_unlock(hashtext('enfileira_sem_titular'));
    raise;
  end;

  perform pg_advisory_unlock(hashtext('enfileira_sem_titular'));
  return v_n;
end;
$$;

commit;

notify pgrst, 'reload schema';

-- CONFERIR:
--   select count(*) from processos_segredo_justica;
--   select public.contar_processos_incidente(p_segredo_justica => 'sim');
--   select position('processos_segredo_justica' in pg_get_functiondef('public.buscar_processos_incidente'::regproc)) > 0;
