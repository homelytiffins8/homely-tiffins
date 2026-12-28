-- Delete (and restore) a dish from the owner dashboard Dishes tab.
-- Soft delete: the catalogue row stays with deleted_at set, so the same spelling on a future
-- menu or order resolves to it and is then skipped (it never comes back as a new dish).
-- Past orders keep their original label text; their link to the dish is removed and kept in
-- cx.deleted_dish_links so Restore can put every link back.

alter table public.dish_catalog add column if not exists deleted_at timestamptz;
alter table public.dish_catalog add column if not exists deleted_by text;

create table if not exists cx.deleted_dish_links (
  id bigserial primary key,
  dish_id uuid not null references public.dish_catalog(id),
  kind text not null check (kind in ('component', 'menu')),
  component_id bigint,
  publication_id bigint,
  role text,
  premium boolean,
  created_at timestamptz not null default now()
);
create index if not exists deleted_dish_links_dish_idx on cx.deleted_dish_links(dish_id);
revoke all on cx.deleted_dish_links from public, anon, authenticated;

-- New order lines naming a deleted dish: keep the label, drop the link (remembered for Restore).
create or replace function cx.trg_skip_deleted_dish_component() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.dish_id is not null and exists (select 1 from public.dish_catalog where id = new.dish_id and deleted_at is not null) then
    insert into cx.deleted_dish_links(dish_id, kind, component_id) values (new.dish_id, 'component', new.id);
    new.dish_id := null;
  end if;
  return new;
end $$;
drop trigger if exists skip_deleted_dish on public.order_snapshot_components;
create trigger skip_deleted_dish before insert or update of dish_id on public.order_snapshot_components
  for each row execute function cx.trg_skip_deleted_dish_component();

-- New menus naming a deleted dish: skip that menu row (remembered for Restore).
create or replace function cx.trg_skip_deleted_dish_menu() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.dish_catalog where id = new.dish_id and deleted_at is not null) then
    insert into cx.deleted_dish_links(dish_id, kind, publication_id, role, premium) values (new.dish_id, 'menu', new.publication_id, new.role, new.premium);
    return null;
  end if;
  return new;
end $$;
drop trigger if exists skip_deleted_dish on public.menu_publication_dishes;
create trigger skip_deleted_dish before insert or update of dish_id on public.menu_publication_dishes
  for each row execute function cx.trg_skip_deleted_dish_menu();

revoke all on function cx.trg_skip_deleted_dish_component() from public, anon, authenticated;
revoke all on function cx.trg_skip_deleted_dish_menu() from public, anon, authenticated;

create or replace function public.staff_delete_dish(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_comp int; v_menu int;
begin
  perform cx.require_staff();
  if not exists (select 1 from public.dish_catalog where id = p_id and merged_into is null and deleted_at is null) then
    raise exception 'dish not found or already deleted';
  end if;
  insert into cx.deleted_dish_links(dish_id, kind, component_id)
    select p_id, 'component', c.id from public.order_snapshot_components c where c.dish_id = p_id;
  get diagnostics v_comp = row_count;
  perform set_config('cx.allow_snapshot_edit', 'on', true);
  update public.order_snapshot_components set dish_id = null where dish_id = p_id;
  perform set_config('cx.allow_snapshot_edit', 'off', true);
  insert into cx.deleted_dish_links(dish_id, kind, publication_id, role, premium)
    select p_id, 'menu', m.publication_id, m.role, m.premium from public.menu_publication_dishes m where m.dish_id = p_id;
  get diagnostics v_menu = row_count;
  delete from public.menu_publication_dishes where dish_id = p_id;
  delete from public.customer_dish_stats where dish_id = p_id;
  update public.dish_catalog set deleted_at = now(), deleted_by = cx.staff_email() where id = p_id;
  perform cx.request_refresh('dish_deleted');
  return jsonb_build_object('ok', true, 'order_lines_unlinked', v_comp, 'menu_rows_removed', v_menu);
end $$;

create or replace function public.staff_restore_dish(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_comp int; v_menu int;
begin
  perform cx.require_staff();
  if not exists (select 1 from public.dish_catalog where id = p_id and deleted_at is not null) then
    raise exception 'dish is not deleted';
  end if;
  update public.dish_catalog set deleted_at = null, deleted_by = null where id = p_id;
  perform set_config('cx.allow_snapshot_edit', 'on', true);
  update public.order_snapshot_components c set dish_id = p_id
    from cx.deleted_dish_links l where l.dish_id = p_id and l.kind = 'component' and l.component_id = c.id and c.dish_id is null;
  get diagnostics v_comp = row_count;
  perform set_config('cx.allow_snapshot_edit', 'off', true);
  insert into public.menu_publication_dishes(publication_id, dish_id, role, premium)
    select distinct on (l.publication_id, l.role) l.publication_id, p_id, l.role, coalesce(l.premium, false)
    from cx.deleted_dish_links l
    where l.dish_id = p_id and l.kind = 'menu' and exists (select 1 from public.menu_publications p where p.id = l.publication_id)
    order by l.publication_id, l.role, l.id
  on conflict do nothing;
  get diagnostics v_menu = row_count;
  delete from cx.deleted_dish_links where dish_id = p_id;
  perform cx.request_refresh('dish_restored');
  return jsonb_build_object('ok', true, 'order_lines_relinked', v_comp, 'menu_rows_restored', v_menu);
end $$;

revoke all on function public.staff_delete_dish(uuid) from public, anon;
revoke all on function public.staff_restore_dish(uuid) from public, anon;
grant execute on function public.staff_delete_dish(uuid) to authenticated;
grant execute on function public.staff_restore_dish(uuid) to authenticated;

-- Catalogue: active dishes as before, plus deleted ones flagged so the tab can offer Restore.
create or replace function public.staff_dish_catalog() returns jsonb language plpgsql security definer set search_path = '' as $$
begin perform cx.require_staff();
  return coalesce((select jsonb_agg(jsonb_build_object('id', dc.id, 'name', dc.canonical_name, 'category', dc.category,
      'aliases', (select coalesce(jsonb_agg(a.original_label order by a.original_label), '[]') from public.dish_aliases a where a.dish_id = dc.id),
      'orders', case when dc.deleted_at is null
        then (select count(distinct c.order_id) from public.order_snapshot_components c where c.dish_id = dc.id)
        else (select count(distinct c.order_id) from cx.deleted_dish_links l join public.order_snapshot_components c on c.id = l.component_id where l.dish_id = dc.id and l.kind = 'component') end,
      'deleted', dc.deleted_at is not null, 'deleted_at', dc.deleted_at, 'deleted_by', dc.deleted_by)
      order by (dc.deleted_at is not null), dc.category, dc.canonical_name)
    from public.dish_catalog dc where dc.merged_into is null), '[]'::jsonb); end $$;

create or replace function public.staff_update_dish(p_id uuid, p_name text, p_category text) returns void
language plpgsql security definer set search_path = '' as $$
begin perform cx.require_staff();
  if p_category not in ('sabji','dal','rice','raita','sweet','salad','bread','other') then raise exception 'invalid category'; end if;
  update public.dish_catalog set canonical_name = coalesce(nullif(cx.clean_text(p_name, 80), ''), canonical_name), category = p_category where id = p_id and merged_into is null and deleted_at is null;
  perform cx.request_refresh('dish_updated');
end $$;

create or replace function public.staff_merge_dishes(p_from uuid, p_into uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform cx.require_staff();
  if p_from = p_into then raise exception 'choose two different dishes'; end if;
  if not exists (select 1 from public.dish_catalog where id = p_from and merged_into is null and deleted_at is null) or not exists (select 1 from public.dish_catalog where id = p_into and merged_into is null and deleted_at is null) then
    raise exception 'both dishes must exist and be active';
  end if;
  perform set_config('cx.allow_snapshot_edit', 'on', true);
  update public.order_snapshot_components set dish_id = p_into where dish_id = p_from;
  perform set_config('cx.allow_snapshot_edit', 'off', true);
  delete from public.menu_publication_dishes a using public.menu_publication_dishes b
    where a.dish_id = p_from and b.dish_id = p_into and a.publication_id = b.publication_id and a.role = b.role;
  update public.menu_publication_dishes set dish_id = p_into where dish_id = p_from;
  update public.dish_aliases set dish_id = p_into where dish_id = p_from;
  update public.dish_catalog set merged_into = p_into where id = p_from;
  perform cx.request_refresh('dish_merged');
  return jsonb_build_object('ok', true, 'queued', true);
end $$;

-- Customer preference form: don't offer deleted dishes.
do $$
declare d text := pg_get_functiondef('public.pref_form_get'::regproc);
begin
  if position('dc.deleted_at is null' in d) = 0 then
    d := replace(d, 'dc.merged_into is null', 'dc.merged_into is null and dc.deleted_at is null');
    execute d;
  end if;
end $$;
