-- Full analysis refresh (cx.refresh_all) now takes longer than the 8 s statement_timeout
-- of the "authenticated" role (8.5 s for 335 customers on 28 Dec 2026), so staff RPCs that
-- ran it inline (merge dish, edit dish, Refresh analysis) were cancelled and rolled back.
-- They now only queue a refresh; a pg_cron job runs it in the background within a minute.

create table if not exists cx.pending_refresh (
  id int primary key default 1 check (id = 1),
  trigger text not null,
  requested_at timestamptz not null default now()
);
revoke all on cx.pending_refresh from public, anon, authenticated;

create or replace function cx.request_refresh(p_trigger text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  insert into cx.pending_refresh(id, trigger, requested_at) values (1, p_trigger, now())
  on conflict (id) do update set trigger = excluded.trigger, requested_at = excluded.requested_at;
end $$;

create or replace function cx.run_pending_refresh() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_trigger text;
begin
  if not pg_try_advisory_xact_lock(hashtext('cx.run_pending_refresh')) then return null; end if;
  delete from cx.pending_refresh where id = 1 returning trigger into v_trigger;
  if v_trigger is null then return null; end if;
  return cx.refresh_all(v_trigger);
end $$;
revoke all on function cx.request_refresh(text) from public, anon, authenticated;
revoke all on function cx.run_pending_refresh() from public, anon, authenticated;

select cron.unschedule(jobid) from cron.job where jobname = 'cx_pending_refresh';
select cron.schedule('cx_pending_refresh', '* * * * *', $$select cx.run_pending_refresh()$$);

create or replace function public.staff_merge_dishes(p_from uuid, p_into uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform cx.require_staff();
  if p_from = p_into then raise exception 'choose two different dishes'; end if;
  if not exists (select 1 from public.dish_catalog where id = p_from and merged_into is null) or not exists (select 1 from public.dish_catalog where id = p_into and merged_into is null) then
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

create or replace function public.staff_update_dish(p_id uuid, p_name text, p_category text) returns void
language plpgsql security definer set search_path = '' as $$
begin perform cx.require_staff();
  if p_category not in ('sabji','dal','rice','raita','sweet','salad','bread','other') then raise exception 'invalid category'; end if;
  update public.dish_catalog set canonical_name = coalesce(nullif(cx.clean_text(p_name, 80), ''), canonical_name), category = p_category where id = p_id and merged_into is null;
  perform cx.request_refresh('dish_updated');
end $$;

create or replace function public.staff_refresh_analysis(p_customer uuid default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare res jsonb;
begin
  perform cx.require_staff();
  if p_customer is null then
    perform cx.request_refresh('manual_staff');
    res := jsonb_build_object('ok', true, 'queued', true);
  else
    res := cx.refresh_customer(cx.root_of(p_customer));
  end if;
  return res || jsonb_build_object('errors_list', (select coalesce(jsonb_agg(row_to_json(e)), '[]') from (select id, customer_id, order_id, context, error, created_at from public.analysis_errors where resolved_at is null order by id desc limit 20) e));
end $$;
