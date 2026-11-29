-- Signed-in orders (2026-11-29)
--  * orders.signed_in: set by place_order when the order's phone is the
--    signed-in My Homely customer's verified number (or one merged with it).
--    Own column (not `extra`) so the owner dashboard's full-row writes can't drop it.
--  * Saved customer details (customers.name/tower/flat):
--      - signed-in order  → updated when the order is placed
--      - guest order      → updated only when the order is marked delivered,
--                           and never for a number that has a My Homely account
--  * Homely Points: only signed-in orders earn points or count toward
--    milestone rewards (free meal / cashback).

alter table public.orders add column if not exists signed_in boolean not null default false;

-- ── place_order: mark signed-in orders; guests no longer overwrite details ──
do $do$
declare
  v_def text := pg_get_functiondef('public.place_order(jsonb)'::regprocedure);
  v_old1 text := E'    tower           = v_tower,\n    flat            = v_flat,\n    name            = v_name,';
  v_new1 text := E'    tower           = case when v_phone = any(coalesce(cx.my_phones(), ''{}''::text[])) then v_tower else customers.tower end,\n'
              || E'    flat            = case when v_phone = any(coalesce(cx.my_phones(), ''{}''::text[])) then v_flat else customers.flat end,\n'
              || E'    name            = case when v_phone = any(coalesce(cx.my_phones(), ''{}''::text[])) then v_name else customers.name end,';
  v_old2 text := E'  if v_points_used > 0 then\n    insert into public.loyalty_ledger';
  v_new2 text := E'  if v_phone = any(coalesce(cx.my_phones(), ''{}''::text[])) then\n'
              || E'    update public.orders set signed_in = true where id = v_inserted_id;\n'
              || E'  end if;\n\n'
              || v_old2;
begin
  if position('signed_in = true' in v_def) > 0 then return; end if; -- already patched
  if position(v_old1 in v_def) = 0 then raise exception 'place_order customers update not found — not patched'; end if;
  if position(v_old2 in v_def) = 0 then raise exception 'place_order ledger anchor not found — not patched'; end if;
  execute replace(replace(v_def, v_old1, v_new1), v_old2, v_new2);
end $do$;

-- ── loyalty_award: guest orders earn nothing and don't count ──
do $do$
declare
  v_def text := pg_get_functiondef('cx.loyalty_award(public.orders)'::regprocedure);
  v_old text := E'  insert into public.loyalty_counted_orders (order_id) values (o.id) on conflict (order_id) do nothing;';
  v_new text := E'  if not coalesce(o.signed_in, false) then return; end if; -- only signed-in orders earn / count\n' || v_old;
begin
  if position('o.signed_in' in v_def) > 0 then return; end if;
  if position(v_old in v_def) = 0 then raise exception 'loyalty_award anchor not found — not patched'; end if;
  execute replace(v_def, v_old, v_new);
end $do$;

-- ── Guest order delivered → saved details follow it (no account, newest only) ──
create or replace function cx.trg_customer_details()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  begin
    if new.status = 'delivered'
       and (tg_op = 'INSERT' or old.status is distinct from 'delivered')
       and not coalesce(new.signed_in, false)
       and coalesce(trim(new.phone), '') <> ''
       and not exists (select 1 from public.customer_accounts a where a.phone = any(cx.phones_of(new.phone)))
       and not exists (select 1 from public.orders o2
                       where o2.phone = new.phone and o2.status = 'delivered'
                         and o2.created_at > new.created_at and o2.id <> new.id)
    then
      update public.customers c
         set name  = coalesce(nullif(trim(new.customer_name), ''), c.name),
             tower = coalesce(nullif(trim(new.tower), ''), c.tower),
             flat  = coalesce(nullif(trim(new.flat), ''), c.flat),
             updated_at = now()
       where c.phone = new.phone
         and (c.name is distinct from coalesce(nullif(trim(new.customer_name), ''), c.name)
              or c.tower is distinct from coalesce(nullif(trim(new.tower), ''), c.tower)
              or c.flat is distinct from coalesce(nullif(trim(new.flat), ''), c.flat));
    end if;
  exception when others then
    perform cx.log_error(null, new.id, 'customer_details_trigger', sqlerrm);
  end;
  return new;
end $$;
revoke all on function cx.trg_customer_details() from public, anon, authenticated;

drop trigger if exists customer_details_on_delivery on public.orders;
create trigger customer_details_on_delivery
  after insert or update of status on public.orders
  for each row execute function cx.trg_customer_details();
