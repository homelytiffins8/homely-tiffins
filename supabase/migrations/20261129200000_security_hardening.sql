-- Security hardening (2026-11-29)
--  1. app_data: the public may read only the storefront config keys. The retired
--     pre-migration blobs (customers, credit ledger, old orders, polls, messages)
--     are moved to a private backup table and removed from app_data.
--  2. push_subscriptions: no direct table access for the public; saving a
--     subscription goes through save_push_subscription().
--  3. get_orders_by_phone: returns orders only to the signed-in owner of that
--     number, or for order ids this device placed itself.
--  4. place_order: item names/prices stored on the order are rebuilt on the
--     server from the item id, so the kitchen never sees a customer-typed name.

-- ── 1. app_data ────────────────────────────────────────────────────────────
create table if not exists public.retired_app_data_backup_20261129 (
  key text primary key,
  value jsonb,
  updated_at timestamptz,
  backed_up_at timestamptz not null default now()
);
alter table public.retired_app_data_backup_20261129 enable row level security;
revoke all on public.retired_app_data_backup_20261129 from anon, authenticated;

insert into public.retired_app_data_backup_20261129 (key, value, updated_at)
select key, value, updated_at from public.app_data
where key in ('ht_orders_today', 'ht_orders_history', 'ht_customers', 'ht_credit_ledger',
              'ht_contact_messages', 'ht_poll_responses', 'ht_tiffin_tracker', 'orders')
on conflict (key) do nothing;

delete from public.app_data
where key in ('ht_orders_today', 'ht_orders_history', 'ht_customers', 'ht_credit_ledger',
              'ht_contact_messages', 'ht_poll_responses', 'ht_tiffin_tracker', 'orders')
  and key in (select key from public.retired_app_data_backup_20261129);

drop policy if exists "Anyone can read" on public.app_data;
drop policy if exists app_data_public_read on public.app_data;
drop policy if exists app_data_staff_read on public.app_data;
create policy app_data_public_read on public.app_data for select to anon, authenticated
  using (key in ('ht_menu', 'ht_plan_config', 'ht_kitchen_open', 'ht_kitchen_pause', 'ht_poll',
                 'ht_contact_info', 'ht_promo_codes', 'ht_referral_config', 'ht_last_open_date'));
create policy app_data_staff_read on public.app_data for select to authenticated
  using ((select public.is_staff()));

-- ── 2. push_subscriptions ─────────────────────────────────────────────────
drop policy if exists "anyone can look up a subscription by endpoint" on public.push_subscriptions;
drop policy if exists "anyone can update a subscription by endpoint" on public.push_subscriptions;
drop policy if exists "anyone can upsert their own subscription" on public.push_subscriptions;
revoke all on public.push_subscriptions from anon, authenticated;

create or replace function public.save_push_subscription(p_endpoint text, p_keys jsonb, p_phone text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare v_phone text := trim(coalesce(p_phone, ''));
begin
  if coalesce(p_endpoint, '') !~ '^https://' or length(p_endpoint) > 1000 then
    raise exception 'INVALID: endpoint';
  end if;
  if jsonb_typeof(p_keys) is distinct from 'object' or coalesce(p_keys ->> 'p256dh', '') = ''
     or coalesce(p_keys ->> 'auth', '') = '' or length(p_keys::text) > 500 then
    raise exception 'INVALID: keys';
  end if;
  if v_phone !~ '^\d{10}$' then raise exception 'INVALID: phone'; end if;
  insert into public.push_subscriptions (endpoint, keys, phone, updated_at)
  values (p_endpoint, jsonb_build_object('p256dh', p_keys ->> 'p256dh', 'auth', p_keys ->> 'auth'), v_phone, now())
  on conflict (endpoint) do update
    set keys = excluded.keys, phone = excluded.phone, updated_at = now();
end $$;
revoke all on function public.save_push_subscription(text, jsonb, text) from public;
grant execute on function public.save_push_subscription(text, jsonb, text) to anon, authenticated;

-- ── 3. get_orders_by_phone ────────────────────────────────────────────────
drop function if exists public.get_orders_by_phone(text);
create or replace function public.get_orders_by_phone(p_phone text, p_order_ids text[] default null)
returns setof public.orders
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_phone text := trim(coalesce(p_phone, ''));
  v_mine text[] := cx.my_phones();
begin
  if v_phone !~ '^\d{10}$' then return; end if;
  if v_mine is not null and v_phone = any(v_mine) then
    return query
      select * from public.orders o
      where o.phone = v_phone and o.created_at >= now() - interval '7 days'
      order by o.created_at desc limit 30;
  elsif p_order_ids is not null and cardinality(p_order_ids) > 0 then
    return query
      select * from public.orders o
      where o.phone = v_phone and o.id = any(p_order_ids[1:50])
        and o.created_at >= now() - interval '7 days'
      order by o.created_at desc limit 30;
  end if;
end $$;
revoke all on function public.get_orders_by_phone(text, text[]) from public;
grant execute on function public.get_orders_by_phone(text, text[]) to anon, authenticated;

-- ── 4. Server-built item names ────────────────────────────────────────────
-- Mirrors the names the order screen builds (PlanModal / extras / menu items).
-- Called by place_order after every item has already been validated and priced.
create or replace function cx.canonical_items(p_items jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_cfg    jsonb := (select value from public.app_data where key = 'ht_plan_config');
  v_menu   jsonb := (select value from public.app_data where key = 'ht_menu');
  v_prices jsonb := coalesce(v_cfg -> 'prices', '{}'::jsonb);
  v_sabjis jsonb := coalesce(v_cfg -> 'sabjis', '[]'::jsonb);
  v_rice   text := coalesce(v_cfg ->> 'rice', '');
  v_salad  text := coalesce(v_cfg ->> 'salad', '');
  v_raita  text := coalesce(v_cfg ->> 'raita', '');
  v_sweet  text := coalesce(v_cfg ->> 'sweet', '');
  v_np     text[];
  v_out    jsonb := '[]'::jsonb;
  it       jsonb;
  v_id     text;
  p        text[];
  v_name   text;
  v_price  numeric;
  v_mi     jsonb;
begin
  select array_agg(nm order by n) into v_np from (
    select s ->> 'name' nm, n from jsonb_array_elements(v_sabjis) with ordinality t(s, n)
    where not coalesce((s ->> 'premium')::boolean, false) and coalesce(trim(s ->> 'name'), '') <> ''
    order by n limit 2) x;

  for it in select * from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) loop
    v_id := coalesce(it ->> 'id', '');
    p := string_to_array(v_id, ':');
    v_name := null; v_price := null;

    if p[1] = 'gold' then
      v_price := coalesce((v_prices ->> 'gold')::numeric, 0)
        + case when p[2] = 'large' then coalesce((v_prices ->> 'goldLargeSurcharge')::numeric, 0) else 0 end;
      v_name := format('Homely Gold (%s) — %s, %s, %s, %s, %s',
        case when p[2] = 'large' then 'Large' else 'Medium' end,
        case when p[3] = 'paratha3' then '3 Ghee Paratha' else '4 Ghee Chapati' end,
        (select string_agg(s ->> 'name', ' + ' order by n) from jsonb_array_elements(v_sabjis) with ordinality t(s, n)
          where s ->> 'id' = any(string_to_array(p[4], '+'))),
        v_rice, case when p[5] = 'raita' then v_raita else v_sweet end, v_salad);
    elsif p[1] = 'goldmini' then
      v_price := coalesce((v_prices ->> 'goldMini')::numeric, 0);
      v_name := format('Homely Gold Mini — 4 Ghee Chapati, %s, %s, %s',
        (select s ->> 'name' from jsonb_array_elements(v_sabjis) s where s ->> 'id' = p[2] limit 1),
        case when p[3] = 'raita' then v_raita else v_sweet end, v_salad);
    elsif v_id = 'plan-standard' then
      v_price := coalesce((v_prices ->> 'standard')::numeric, 0);
      v_name := format('Homely Standard — 4 Chapati, %s + %s, Steamed Rice, Standard Salad', v_np[1], v_np[2]);
    elsif v_id = 'plan-standard:chapati' then
      v_price := coalesce((v_prices ->> 'standard')::numeric, 0);
      v_name := format('Homely Standard (2 chapatis extra) — 6 Chapati, %s + %s, Standard Salad', v_np[1], v_np[2]);
    elsif p[1] = 'mini' then
      v_price := coalesce((v_prices ->> 'mini')::numeric, 0);
      v_name := format(case when p[3] = 'rice' then 'Homely Mini (Rice) — Steamed Rice, %s, Standard Salad'
                            else 'Homely Mini — 4 Chapati, %s, Standard Salad' end,
        (select s ->> 'name' from jsonb_array_elements(v_sabjis) s where s ->> 'id' = p[2] limit 1));
    elsif v_id = 'extra-raita' then
      v_price := coalesce((v_prices ->> 'raita')::numeric, 0); v_name := v_raita || ' (Raita of the Day)';
    elsif v_id = 'extra-salad' then
      v_price := coalesce((v_prices ->> 'salad')::numeric, 0); v_name := v_salad || ' (Salad of the Day)';
    elsif v_id = 'extra-sweet' then
      v_price := coalesce((v_prices ->> 'sweet')::numeric, 0); v_name := v_sweet || ' (Sweet of the Day)';
    else
      select elem into v_mi from jsonb_array_elements(coalesce(v_menu -> 'items', '[]'::jsonb)) elem
      where elem ->> 'id' = v_id limit 1;
      if v_mi is not null then
        v_name := v_mi ->> 'name';
        v_price := coalesce((v_mi ->> 'price')::numeric, 0);
      end if;
    end if;

    v_out := v_out || jsonb_build_array(it || jsonb_strip_nulls(jsonb_build_object('name', v_name, 'price', v_price)));
  end loop;
  return v_out;
end $$;
revoke all on function cx.canonical_items(jsonb) from public, anon, authenticated;

-- Patch only the insert line of the live place_order, so any env-specific
-- differences elsewhere in the function are kept as they are.
do $do$
declare
  v_def text := pg_get_functiondef('public.place_order(jsonb)'::regprocedure);
  v_old text := E'    p_order->''items'',\n    v_final_total,';
  v_new text := E'    cx.canonical_items(p_order->''items''),\n    v_final_total,';
begin
  if position(v_new in v_def) > 0 then return; end if; -- already patched
  if position(v_old in v_def) = 0 then raise exception 'place_order insert line not found — not patched'; end if;
  execute replace(v_def, v_old, v_new);
end $do$;
