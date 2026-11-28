-- Filtro "Segredo de justiça" rápido: marca no próprio incidente (incidentes.segredo_justica) + índice parcial.
--
-- Evidência (EXPLAIN ANALYZE no SQL Editor, 28/11/2026, filtro 'sim' via processos_segredo_justica, limit 51):
--   Index Scan idx_incidentes_valor_efetivo percorre os incidentes do MAIOR valor para o menor e checa cada um na
--   tabela de segredo: 180.011 incidentes lidos, 163.349 probes, 21,2 s. Os restritos ficam quase todos no FIM da
--   ordem por valor (valor baixo/nulo), então a busca nunca acha 51 cedo -> statement timeout (8 s) na API.
-- Solução: coluna booleana em incidentes (true = o nº DEPRE do incidente está em processos_segredo_justica) e índice
--   PARCIAL só dessas linhas, já na ordem de valor da grade -> o 'sim' lê 51 entradas do índice e para.
--
-- PARTE 1 (uma transação): coluna, gatilhos, backfill e troca do trecho do filtro nas RPCs da grade.
-- PARTE 2: índice parcial. Pode rodar o arquivo inteiro de uma vez.
--
-- Gatilhos que mantêm a coluna:
--   - processos_segredo_justica recebe um CNJ  -> marca os incidentes com esse numero_depre;
--   - incidente é inserido ou troca o numero_depre -> recalcula a marca.
-- A coluna só vale true ou NULL (NULL = não está em segredo / não verificado).
--
-- ROLLBACK:
--   reaplicar a parte 4a de 2026-11-28_tabela_segredo_justica.sql (ou o fix) nas RPCs;
--   drop index if exists idx_incidentes_segredo_valor;
--   drop trigger if exists incidentes_segredo_justica_ins on incidentes; drop trigger if exists incidentes_segredo_justica_upd on incidentes;
--   drop trigger if exists processos_segredo_justica_marca on processos_segredo_justica;
--   drop function if exists public.trg_incidentes_segredo_justica(); drop function if exists public.trg_processos_segredo_justica_marca();
--   alter table incidentes drop column if exists segredo_justica;

-- ============================== PARTE 1 ==============================
begin;

-- 1) coluna (nullable, sem default: instantâneo, não reescreve a tabela)
alter table public.incidentes add column if not exists segredo_justica boolean;

-- 2a) CNJ entra na tabela de segredo -> marca os incidentes (idx_incidentes_numero_depre)
create or replace function public.trg_processos_segredo_justica_marca()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  update incidentes set segredo_justica = true
   where numero_depre = new.processo_codigo and segredo_justica is not true;
  return new;
end;
$$;

drop trigger if exists processos_segredo_justica_marca on public.processos_segredo_justica;
create trigger processos_segredo_justica_marca
  after insert on public.processos_segredo_justica
  for each row execute function public.trg_processos_segredo_justica_marca();

-- 2b) incidente novo ou com numero_depre trocado -> recalcula a marca
create or replace function public.trg_incidentes_segredo_justica()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  new.segredo_justica := case
    when new.numero_depre is not null
         and exists (select 1 from processos_segredo_justica s where s.processo_codigo = new.numero_depre)
    then true end;
  return new;
end;
$$;

drop trigger if exists incidentes_segredo_justica_ins on public.incidentes;
create trigger incidentes_segredo_justica_ins
  before insert on public.incidentes
  for each row
  when (new.numero_depre is not null)
  execute function public.trg_incidentes_segredo_justica();

drop trigger if exists incidentes_segredo_justica_upd on public.incidentes;
create trigger incidentes_segredo_justica_upd
  before update of numero_depre on public.incidentes
  for each row
  when (new.numero_depre is distinct from old.numero_depre)
  execute function public.trg_incidentes_segredo_justica();

-- 3) backfill (parte da tabela pequena; entra em incidentes por numero_depre)
update public.incidentes i
   set segredo_justica = true
  from public.processos_segredo_justica s
 where s.processo_codigo = i.numero_depre
   and i.segredo_justica is not true;

-- 4) RPCs da grade: troca SÓ o trecho do filtro (versão viva = a de 2026-11-28_tabela_segredo_justica.sql)
do $do$
declare
  v_fn text;
  v_def text;
  v_old_sim text := $o$and i.numero_depre in (select sj.processo_codigo from processos_segredo_justica sj)$o$;
  v_new_sim text := $o$and i.segredo_justica$o$;
  v_old_nao text := $o$and not exists (select 1 from processos_segredo_justica sj where sj.processo_codigo = i.numero_depre)$o$;
  v_new_nao text := $o$and i.segredo_justica is not true$o$;
begin
  foreach v_fn in array array['buscar_processos_incidente', 'contar_processos_incidente'] loop
    select pg_get_functiondef(p.oid) into strict v_def
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = v_fn;
    if position(v_new_nao in v_def) > 0 then
      continue;  -- já aplicado numa execução anterior
    end if;
    if position(v_old_sim in v_def) = 0 or position(v_old_nao in v_def) = 0 then
      raise exception '%: trecho do filtro não encontrado (a versão viva não é a da tabela de 28/11). Nada aplicado.', v_fn;
    end if;
    execute replace(replace(v_def, v_old_sim, v_new_sim), v_old_nao, v_new_nao);
  end loop;
end
$do$;

commit;

notify pgrst, 'reload schema';

-- Conferir a parte 1:
--   select count(*) from incidentes where segredo_justica;


-- ============================== PARTE 2 ==============================
-- Índice parcial na MESMA expressão/ordem de idx_incidentes_valor_efetivo (a da grade), só das linhas em segredo.
-- Sem CONCURRENTLY: o SQL Editor roda o arquivo numa transação só e recusa CONCURRENTLY (erro 25001, 28/11).
-- Bloqueia INSERT/UPDATE em incidentes enquanto constrói (~1 min); os workers só esperam, não falham.
-- O arquivo inteiro pode ser rodado de uma vez e repetido (tudo idempotente).
create index if not exists idx_incidentes_segredo_valor
  on public.incidentes ((coalesce(valor_depre, valor_acao)) desc nulls last)
  where segredo_justica;

-- Conferir a parte 2 (esperado: Index Scan using idx_incidentes_segredo_valor, poucos ms):
--   explain (analyze, buffers)
--   select i.id from incidentes i join processos p on p.id = i.processo_id
--    where p.flag_sp and i.segredo_justica
--    order by coalesce(i.valor_depre, i.valor_acao) desc nulls last limit 51;
