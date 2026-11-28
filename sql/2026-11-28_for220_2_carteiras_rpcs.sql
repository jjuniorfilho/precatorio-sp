-- =====================================================================================================
-- FOR-222 (FOR-220 · Módulo Carteira) — SQL 2 de 4: RPCs carteira_*
-- =====================================================================================================
-- Por quê
--   CRUD das carteiras privadas por usuário, com isolamento dono/admin e limites por login.
--   Especificação: .claude/sessions/for-220-modulo-carteira/architecture.md §4 e
--   .claude/sessions/for-222-carteira-sql-base/architecture.md §3 (assinaturas e erros).
--
-- Pré-requisitos: FOR-221 (public.is_admin()) e SQL 1 (2026-11-28_for220_1_carteiras_tabelas_helpers.sql).
--
-- Regras comuns
--   - Quem chama precisa passar em is_admin_or_parceiro(); senão 'forbidden' (42501). Crawler e anon não passam.
--   - Acesso a uma carteira: dono (owner_id = auth.uid()) ou admin. Carteira inexistente também dá
--     'forbidden' (não deixa sondar ids alheios).
--   - Limites SEMPRE do dono da carteira, mesmo quando o admin age. Dono admin = sem limite.
--     Sem linha em usuarios_limites ou valor NULL = sem limite.
--   - max_itens é a soma das linhas de carteira_itens em todas as carteiras do dono.
--   - Escritas que podem estourar limite (criar, adicionar, mover) pegam
--     pg_advisory_xact_lock(hashtext('carteira:'||owner)) ANTES de contar: conta e grava sob o lock.
--
-- Erros de negócio (o frontend traduz pela message):
--   forbidden          42501
--   limite_carteiras   P0001  detail = max_carteiras
--   limite_itens       P0001  detail = quantos itens ainda cabem, hint = max_itens  (lote rejeitado inteiro)
--   nome_duplicado     P0001
--   nome_invalido      22023  (vazio ou > 80 caracteres)
--   tipo_invalido      22023  (p_tipo fora de 'incidente'/'processo')
--   owner_obrigatorio  22023  (service_role criando sem p_owner_id)
--   owner_invalido     22023  (p_owner_id que não existe em auth.users)
--   lote_grande        22023  detail = 500 (teto de ids por chamada em adicionar/remover_itens/marcas)
--   conflito           40001  (item ou carteira mudou durante o mover; repetir)
--
-- Validação local: sql/sandbox/for220_validate_local.sh.
--
-- ROLLBACK:
--   begin;
--   drop function if exists public.carteira_listar(uuid, boolean), public.carteira_criar(text, uuid),
--     public.carteira_renomear(uuid, text), public.carteira_excluir(uuid),
--     public.carteira_adicionar(uuid, uuid[], text), public.carteira_mover_item(uuid, uuid),
--     public.carteira_remover_itens(uuid[]), public.carteira_itens_listar(uuid), public.carteira_marcas(uuid[]),
--     public._carteira_guard(), public._carteira_acesso(uuid), public._carteira_limites(uuid),
--     public._carteira_lock(uuid), public._carteira_max_lote(), public._carteira_checa_lote(uuid[]);
--   commit;
-- =====================================================================================================

begin;
set local role postgres;
set local lock_timeout = '15s';

-- Pré-requisito: SQL 1 (plpgsql só valida o corpo na 1ª chamada; sem isto as RPCs nasceriam quebradas)
do $$
begin
  if to_regclass('public.carteiras') is null or to_regclass('public.carteira_itens') is null
     or to_regclass('public.usuarios_limites') is null
     or to_regprocedure('public.is_admin_or_parceiro()') is null then
    raise exception 'FOR-222: tabelas/helpers de carteira não existem. Aplique o SQL 1 (sql/2026-11-28_for220_1_carteiras_tabelas_helpers.sql) antes deste arquivo.'
      using errcode = 'P0001';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 0. Helpers internos (não são RPC: sem EXECUTE para anon/authenticated)
-- ---------------------------------------------------------------------------------------------------

create or replace function public._carteira_guard()
returns void
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not coalesce(public.is_admin_or_parceiro(), false) then
    raise exception 'forbidden' using errcode = '42501', hint = 'FOR-220: requer app_metadata.role = admin ou parceiro';
  end if;
end;
$$;

-- Devolve o dono da carteira se quem chama é o dono ou admin; senão (ou se não existe) 'forbidden'.
create or replace function public._carteira_acesso(p_carteira_id uuid)
returns uuid
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_owner uuid;
begin
  select c.owner_id into v_owner from public.carteiras c where c.id = p_carteira_id;
  if v_owner is null
     or not (coalesce(v_owner = auth.uid(), false) or coalesce(public.is_admin(), false)) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return v_owner;
end;
$$;

-- Limites do DONO. Dono admin → sem limite (null, null).
create or replace function public._carteira_limites(p_owner uuid, out max_carteiras int, out max_itens int)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if (coalesce(p_owner = auth.uid(), false) and coalesce(public.is_admin(), false))
     or exists (select 1 from auth.users u
                 where u.id = p_owner and coalesce(u.raw_app_meta_data ->> 'role', '') = 'admin') then
    return;
  end if;
  select l.max_carteiras, l.max_itens into max_carteiras, max_itens
    from public.usuarios_limites l where l.user_id = p_owner;
end;
$$;

-- Teto técnico de ids por chamada (decisão de 2026-11-28), independente do limite comercial do login.
create or replace function public._carteira_max_lote()
returns int
language sql
immutable
security definer
set search_path = public
as $$
  select 500
$$;

create or replace function public._carteira_checa_lote(p_ids uuid[])
returns void
language plpgsql
immutable
security definer
set search_path = public
as $$
begin
  if coalesce(cardinality(p_ids), 0) > public._carteira_max_lote() then
    raise exception 'lote_grande' using errcode = '22023', detail = public._carteira_max_lote()::text;
  end if;
end;
$$;

create or replace function public._carteira_lock(p_owner uuid)
returns void
language sql
volatile
security definer
set search_path = public
as $$
  select pg_advisory_xact_lock(hashtext('carteira:' || p_owner::text))
$$;

revoke all on function public._carteira_guard(), public._carteira_acesso(uuid), public._carteira_limites(uuid),
                       public._carteira_lock(uuid), public._carteira_max_lote(), public._carteira_checa_lote(uuid[])
  from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------------
-- 1. carteira_listar
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_listar(p_owner_id uuid default null, p_todas boolean default false)
returns table (id uuid, owner_id uuid, nome text, qtd_itens bigint, qtd_incidentes bigint,
               created_at timestamptz, updated_at timestamptz)
language plpgsql
stable
security definer
set search_path = public
as $$
#variable_conflict use_column
declare
  v_admin boolean;
  v_todas boolean := false;
  v_alvo  uuid;
begin
  perform public._carteira_guard();
  v_admin := coalesce(public.is_admin(), false);

  if v_admin and coalesce(p_todas, false) then
    v_todas := true;
  elsif v_admin and p_owner_id is not null then
    v_alvo := p_owner_id;
  else
    v_alvo := auth.uid();          -- não-admin: sempre o próprio usuário (ignora os parâmetros)
    if v_alvo is null then
      return;
    end if;
  end if;

  return query
  select c.id, c.owner_id, c.nome,
         (select count(*) from public.carteira_itens ci where ci.carteira_id = c.id),
         (select count(*) from (
            select ci.incidente_id as iid from public.carteira_itens ci
             where ci.carteira_id = c.id and ci.tipo = 'incidente'
            union
            select i.id from public.carteira_itens ci
              join public.incidentes i on i.processo_id = ci.processo_id
             where ci.carteira_id = c.id and ci.tipo = 'processo'
          ) x),
         c.created_at, c.updated_at
    from public.carteiras c
   where v_todas or c.owner_id = v_alvo
   order by lower(c.nome), c.created_at;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 2. carteira_criar
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_criar(p_nome text, p_owner_id uuid default null)
returns uuid
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_nome  text := btrim(coalesce(p_nome, ''));
  v_owner uuid;
  v_max   int;
  v_qtd   int;
  v_id    uuid;
begin
  perform public._carteira_guard();
  if length(v_nome) not between 1 and 80 then
    raise exception 'nome_invalido' using errcode = '22023';
  end if;

  v_owner := case when coalesce(public.is_admin(), false) and p_owner_id is not null
                  then p_owner_id else auth.uid() end;
  if v_owner is null then
    raise exception 'owner_obrigatorio' using errcode = '22023';
  end if;

  perform public._carteira_lock(v_owner);

  select l.max_carteiras into v_max from public._carteira_limites(v_owner) l;
  if v_max is not null then
    select count(*) into v_qtd from public.carteiras c where c.owner_id = v_owner;
    if v_qtd >= v_max then
      raise exception 'limite_carteiras' using errcode = 'P0001', detail = v_max::text;
    end if;
  end if;

  begin
    insert into public.carteiras (owner_id, nome) values (v_owner, v_nome) returning carteiras.id into v_id;
  exception
    when unique_violation then
      raise exception 'nome_duplicado' using errcode = 'P0001';
    when foreign_key_violation then
      raise exception 'owner_invalido' using errcode = '22023';
  end;
  return v_id;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 3. carteira_renomear
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_renomear(p_carteira_id uuid, p_nome text)
returns void
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_nome text := btrim(coalesce(p_nome, ''));
begin
  perform public._carteira_guard();
  perform public._carteira_acesso(p_carteira_id);
  if length(v_nome) not between 1 and 80 then
    raise exception 'nome_invalido' using errcode = '22023';
  end if;
  begin
    update public.carteiras set nome = v_nome, updated_at = now() where id = p_carteira_id;
  exception
    when unique_violation then
      raise exception 'nome_duplicado' using errcode = 'P0001';
  end;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 4. carteira_excluir (itens saem em cascata)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_excluir(p_carteira_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  perform public._carteira_guard();
  perform public._carteira_acesso(p_carteira_id);
  delete from public.carteiras where id = p_carteira_id;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 5. carteira_adicionar
--    p_tipo='incidente' → um item por incidente; 'processo' → distinct incidentes.processo_id dos ids.
--    Ids que não existem em incidentes são ignorados. Idempotente. Lote acima do limite: nada é inserido.
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_adicionar(p_carteira_id uuid, p_incidente_ids uuid[],
                                                     p_tipo text default 'incidente')
returns table (inseridos int, ja_existiam int)
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_owner  uuid;
  v_alvos  uuid[];
  v_total  int;
  v_exist  int;
  v_novos  int;
  v_max    int;
  v_atual  int;
  v_ins    int := 0;
begin
  perform public._carteira_guard();
  perform public._carteira_checa_lote(p_incidente_ids);   -- antes de lock/escrita
  if p_tipo is null or p_tipo not in ('incidente', 'processo') then
    raise exception 'tipo_invalido' using errcode = '22023';
  end if;
  v_owner := public._carteira_acesso(p_carteira_id);

  perform public._carteira_lock(v_owner);

  if p_tipo = 'incidente' then
    select array_agg(distinct i.id) into v_alvos
      from public.incidentes i where i.id = any(coalesce(p_incidente_ids, '{}'::uuid[]));
  else
    select array_agg(distinct i.processo_id) into v_alvos
      from public.incidentes i where i.id = any(coalesce(p_incidente_ids, '{}'::uuid[]));
  end if;
  v_alvos := coalesce(v_alvos, '{}'::uuid[]);
  v_total := cardinality(v_alvos);

  select count(*) into v_exist
    from public.carteira_itens ci
   where ci.carteira_id = p_carteira_id
     and ci.tipo = p_tipo
     and (case when p_tipo = 'incidente' then ci.incidente_id else ci.processo_id end) = any(v_alvos);
  v_novos := v_total - v_exist;

  if v_novos > 0 then
    select l.max_itens into v_max from public._carteira_limites(v_owner) l;
    if v_max is not null then
      select count(*) into v_atual
        from public.carteira_itens ci join public.carteiras c on c.id = ci.carteira_id
       where c.owner_id = v_owner;
      if v_atual + v_novos > v_max then
        raise exception 'limite_itens' using errcode = 'P0001',
          detail = greatest(v_max - v_atual, 0)::text, hint = v_max::text;
      end if;
    end if;

    if p_tipo = 'incidente' then
      insert into public.carteira_itens (carteira_id, tipo, incidente_id)
      select p_carteira_id, 'incidente', x from unnest(v_alvos) x
      on conflict do nothing;
    else
      insert into public.carteira_itens (carteira_id, tipo, processo_id)
      select p_carteira_id, 'processo', x from unnest(v_alvos) x
      on conflict do nothing;
    end if;
    get diagnostics v_ins = row_count;
    update public.carteiras set updated_at = now() where carteiras.id = p_carteira_id;
  end if;

  inseridos := v_ins;
  ja_existiam := v_total - v_ins;
  return next;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 6. carteira_mover_item (sem conversão de tipo)
--    Destino já tem o mesmo item → só apaga a origem. Destino de outro dono (só admin chega aqui)
--    → conta +1 no limite do dono do destino.
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_mover_item(p_item_id uuid, p_destino uuid)
returns text
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_item        record;
  v_carteira    uuid;
  v_owner_orig  uuid;
  v_owner_dest  uuid;
  v_max         int;
  v_atual       int;
begin
  perform public._carteira_guard();

  select ci.carteira_id into v_carteira from public.carteira_itens ci where ci.id = p_item_id;
  if v_carteira is null then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_owner_orig := public._carteira_acesso(v_carteira);
  v_owner_dest := public._carteira_acesso(p_destino);

  if v_carteira = p_destino then
    return 'mesma_carteira';
  end if;

  -- locks em ordem fixa (evita deadlock entre dois movers cruzados)
  if v_owner_orig::text <= v_owner_dest::text then
    perform public._carteira_lock(v_owner_orig);
    if v_owner_dest <> v_owner_orig then perform public._carteira_lock(v_owner_dest); end if;
  else
    perform public._carteira_lock(v_owner_dest);
    perform public._carteira_lock(v_owner_orig);
  end if;

  -- trava as carteiras ANTES do item (mesma ordem do cascade de um carteira_excluir concorrente: carteira → item),
  -- evitando deadlock excluir × mover; carteira apagada no meio do caminho vira 'conflito' em vez de 23503
  if (select count(*) from (select 1 from public.carteiras c where c.id in (v_carteira, p_destino)
                             order by c.id for update) x) < 2 then
    raise exception 'conflito' using errcode = '40001';
  end if;

  select ci.* into v_item from public.carteira_itens ci where ci.id = p_item_id for update;
  if not found or v_item.carteira_id <> v_carteira then
    raise exception 'conflito' using errcode = '40001';
  end if;

  if exists (select 1 from public.carteira_itens d
              where d.carteira_id = p_destino and d.tipo = v_item.tipo
                and d.processo_id is not distinct from v_item.processo_id
                and d.incidente_id is not distinct from v_item.incidente_id) then
    delete from public.carteira_itens where id = p_item_id;
    update public.carteiras set updated_at = now() where id in (v_carteira, p_destino);
    return 'ja_existia_no_destino';
  end if;

  if v_owner_dest <> v_owner_orig then
    select l.max_itens into v_max from public._carteira_limites(v_owner_dest) l;
    if v_max is not null then
      select count(*) into v_atual
        from public.carteira_itens ci join public.carteiras c on c.id = ci.carteira_id
       where c.owner_id = v_owner_dest;
      if v_atual + 1 > v_max then
        raise exception 'limite_itens' using errcode = 'P0001',
          detail = greatest(v_max - v_atual, 0)::text, hint = v_max::text;
      end if;
    end if;
  end if;

  update public.carteira_itens set carteira_id = p_destino where id = p_item_id;
  update public.carteiras set updated_at = now() where id in (v_carteira, p_destino);
  return 'movido';
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 7. carteira_remover_itens (qualquer item de carteira proibida → 42501 no lote inteiro)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_remover_itens(p_item_ids uuid[])
returns int
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_c uuid;
  v_n int;
begin
  perform public._carteira_guard();
  perform public._carteira_checa_lote(p_item_ids);
  for v_c in
    select distinct ci.carteira_id from public.carteira_itens ci where ci.id = any(coalesce(p_item_ids, '{}'::uuid[]))
  loop
    perform public._carteira_acesso(v_c);
  end loop;

  -- a autorização vai junto no DELETE: se um admin mover o item para outra carteira entre a checagem e o
  -- delete, a linha reavaliada deixa de casar e não é apagada
  delete from public.carteira_itens ci
   using public.carteiras c
   where c.id = ci.carteira_id
     and ci.id = any(coalesce(p_item_ids, '{}'::uuid[]))
     and (c.owner_id = auth.uid() or coalesce(public.is_admin(), false));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 8. carteira_itens_listar (itens crus, para mover/remover)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_itens_listar(p_carteira_id uuid)
returns table (id uuid, tipo text, processo_id uuid, incidente_id uuid,
               processo_cnj text, incidente_cnj text, created_at timestamptz)
language plpgsql
stable
security definer
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public._carteira_guard();
  perform public._carteira_acesso(p_carteira_id);

  return query
  select ci.id, ci.tipo, ci.processo_id, ci.incidente_id,
         coalesce(p.cnj, p.processo_codigo),
         coalesce(i.cnj, i.numero_incidente),
         ci.created_at
    from public.carteira_itens ci
    left join public.incidentes i on i.id = ci.incidente_id
    left join public.processos  p on p.id = coalesce(ci.processo_id, i.processo_id)
   where ci.carteira_id = p_carteira_id
   order by ci.created_at, ci.id;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 9. carteira_marcas — carteiras DO USUÁRIO LOGADO que contêm cada incidente (avulso ou via processo)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.carteira_marcas(p_incidente_ids uuid[])
returns table (incidente_id uuid, carteira_id uuid, nome text, tipo text)
language plpgsql
stable
security definer
set search_path = public
as $$
#variable_conflict use_column
declare
  v_uid uuid := auth.uid();
begin
  perform public._carteira_guard();
  perform public._carteira_checa_lote(p_incidente_ids);
  if v_uid is null then
    return;
  end if;

  return query
  select ci.incidente_id, c.id, c.nome, ci.tipo
    from public.carteira_itens ci
    join public.carteiras c on c.id = ci.carteira_id
   where c.owner_id = v_uid
     and ci.tipo = 'incidente'
     and ci.incidente_id = any(coalesce(p_incidente_ids, '{}'::uuid[]))
  union all
  select i.id, c.id, c.nome, ci.tipo
    from public.incidentes i
    join public.carteira_itens ci on ci.tipo = 'processo' and ci.processo_id = i.processo_id
    join public.carteiras c on c.id = ci.carteira_id
   where c.owner_id = v_uid
     and i.id = any(coalesce(p_incidente_ids, '{}'::uuid[]))
   order by 1, 3;
end;
$$;

-- ---------------------------------------------------------------------------------------------------
-- 10. Grants
-- ---------------------------------------------------------------------------------------------------
revoke all on function
  public.carteira_listar(uuid, boolean), public.carteira_criar(text, uuid), public.carteira_renomear(uuid, text),
  public.carteira_excluir(uuid), public.carteira_adicionar(uuid, uuid[], text), public.carteira_mover_item(uuid, uuid),
  public.carteira_remover_itens(uuid[]), public.carteira_itens_listar(uuid), public.carteira_marcas(uuid[])
  from public, anon;
grant execute on function
  public.carteira_listar(uuid, boolean), public.carteira_criar(text, uuid), public.carteira_renomear(uuid, text),
  public.carteira_excluir(uuid), public.carteira_adicionar(uuid, uuid[], text), public.carteira_mover_item(uuid, uuid),
  public.carteira_remover_itens(uuid[]), public.carteira_itens_listar(uuid), public.carteira_marcas(uuid[])
  to authenticated, service_role;

commit;
