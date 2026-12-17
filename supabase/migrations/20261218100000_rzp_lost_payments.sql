-- ─────────────────────────────────────────────────────────────
-- Razorpay: paid but the order never got placed (owner, 18 Dec 2026)
--   15–17 Dec: 11 of 74 online payments were refunded after 15 min because the
--   customer's browser never placed the order (payment sheet closed while UPI
--   was still confirming, or the page was lost while in the UPI app).
--   1 · The cart is kept on the server when the payment starts (rzp_checkouts),
--       so the server can place the order itself once the money arrives
--       (staff-dashboard reconcile / Razorpay webhook) instead of refunding.
--       It still refunds when the kitchen is closed, the cart is no longer
--       valid, it is too late (45 min), or the same phone has since placed
--       another order (they re-ordered, e.g. by cash).
--   2 · An order placed with a payment that was already refunded becomes a
--       cash order to collect (it used to show "ONLINE · NOT PAID").
-- Used only by app/api/razorpay/route.js (service role).
-- ─────────────────────────────────────────────────────────────

-- 1 · Cart kept at payment start
create table if not exists public.rzp_checkouts (
  rzp_order_id  text primary key,
  ht_id         text not null,          -- Homely order id the cart will become
  phone         text,
  user_id       uuid,                   -- signed-in customer (points / rewards), else null
  order_json    jsonb not null,         -- what the browser would send to place_order
  outcome       text,                   -- placed | exists | reordered | too_late | failed: …
  created_at    timestamptz not null default now(),
  done_at       timestamptz
);
create index if not exists rzp_checkouts_ht_idx on public.rzp_checkouts (ht_id);
alter table public.rzp_checkouts enable row level security;
drop policy if exists rzp_checkouts_staff_read on public.rzp_checkouts;
create policy rzp_checkouts_staff_read on public.rzp_checkouts for select to authenticated using (public.is_staff());
revoke insert, update, delete on public.rzp_checkouts from anon, authenticated;

-- 2 · Place the kept cart as a paid-online order.
--     Returns: placed | exists | no_checkout | reordered | too_late | failed: <reason>
create or replace function public.rzp_place_checkout(p_rzp_order_id text, p_payment_id text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  c public.rzp_checkouts;
  v_res jsonb;
  v_out text;
  v_sub text := current_setting('request.jwt.claim.sub', true);
  v_claims text := current_setting('request.jwt.claims', true);
begin
  select * into c from public.rzp_checkouts where rzp_order_id = p_rzp_order_id for update;
  if c.rzp_order_id is null then return 'no_checkout'; end if;
  if exists (select 1 from public.orders where id = c.ht_id) then
    v_out := 'exists';
  elsif c.created_at < now() - interval '45 minutes' then
    v_out := 'too_late';
  elsif exists (select 1 from public.orders o
                where o.phone = c.phone and o.id <> c.ht_id and o.created_at > c.created_at
                  and coalesce(o.status, '') <> 'rejected') then
    v_out := 'reordered';
  else
    -- Act as the customer who paid (Homely Points / rewards need their sign-in).
    if c.user_id is not null then
      perform set_config('request.jwt.claim.sub', c.user_id::text, true);
      perform set_config('request.jwt.claims', jsonb_build_object('sub', c.user_id, 'role', 'authenticated')::text, true);
    end if;
    begin
      v_res := public.place_order(c.order_json || jsonb_build_object('id', c.ht_id, 'payMethod', 'upi', 'payRef', p_payment_id));
      v_out := case when v_res->>'kind' = 'duplicate' then 'exists' else 'placed' end;
    exception when others then
      v_out := 'failed: ' || left(regexp_replace(sqlerrm, '^(ITEM_UNAVAILABLE|INVALID_ORDER):\s*', ''), 200);
    end;
    perform set_config('request.jwt.claim.sub', coalesce(v_sub, ''), true);
    perform set_config('request.jwt.claims', coalesce(v_claims, ''), true);
  end if;
  update public.rzp_checkouts set outcome = v_out, done_at = now() where rzp_order_id = p_rzp_order_id;
  return v_out;
end $$;

-- 3 · Orders placed with an online payment that has been refunded → collect cash.
--     p_payment_id null = all of them. Returns the order ids changed.
create or replace function public.rzp_refunded_to_cash(p_payment_id text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  with ch as (
    update public.orders o
       set pay_method = 'cash', pay_status = 'to_check', pay_checked_at = null, pay_checked_by = null
      from public.rzp_payments r
     where r.payment_id = o.pay_ref and r.kind = 'order' and r.status = 'refunded'
       and (p_payment_id is null or r.payment_id = p_payment_id)
       and o.pay_method = 'upi' and coalesce(o.pay_status, '') in ('to_check', 'unpaid')
       and coalesce(o.status, '') <> 'rejected'
    returning o.id
  )
  select coalesce(jsonb_agg(id), '[]'::jsonb) into v from ch;
  return v;
end $$;

do $$ declare f text; begin
  foreach f in array array[
    'public.rzp_place_checkout(text, text)', 'public.rzp_refunded_to_cash(text)'] loop
    execute 'revoke all on function ' || f || ' from public, anon, authenticated';
    execute 'grant execute on function ' || f || ' to service_role';
  end loop;
end $$;
