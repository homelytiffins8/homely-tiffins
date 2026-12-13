-- ─────────────────────────────────────────────────────────────
-- Razorpay payment gateway (owner, 14 Dec 2026)
--   The "Pay now" option (pay_method 'upi') goes through Razorpay instead of a
--   UPI link: the customer pays first, the order is placed, then the server
--   (/api/razorpay, service role) checks the payment with Razorpay and marks
--   the order paid. No staff check needed. Wallet top-ups are credited the
--   same way. Payments that end up without an order, or whose order is
--   rejected, are refunded by the server.
--   Switch: cx_config payments.gateway = 'razorpay' (absent = old UPI screen).
-- ─────────────────────────────────────────────────────────────

-- 1 · Log of every Razorpay payment the server has handled
create table if not exists public.rzp_payments (
  payment_id    text primary key,
  rzp_order_id  text,
  kind          text not null check (kind in ('order', 'topup')),
  ht_ref        text,            -- Homely order id (kind order) / wallet_ledger id (kind topup)
  phone         text,
  amount        numeric not null, -- rupees
  status        text not null check (status in ('paid', 'mismatch', 'refunded', 'refund_failed')),
  note          text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
create index if not exists rzp_payments_ref_idx on public.rzp_payments (ht_ref);
alter table public.rzp_payments enable row level security;
drop policy if exists rzp_payments_staff_read on public.rzp_payments;
create policy rzp_payments_staff_read on public.rzp_payments for select to authenticated using (public.is_staff());
revoke insert, update, delete on public.rzp_payments from anon, authenticated;

-- 2 · Order paid online. Returns: paid | already | no_order | rejected |
--     duplicate | not_payable | mismatch
create or replace function public.rzp_apply_order(p_order_id text, p_payment_id text, p_rzp_order_id text, p_amount numeric)
returns text language plpgsql security definer set search_path = '' as $$
declare o public.orders; v text;
begin
  if exists (select 1 from public.rzp_payments where payment_id = p_payment_id and status in ('paid', 'refunded')) then
    return 'already';
  end if;
  select * into o from public.orders where id = p_order_id for update;
  if o.id is null then return 'no_order'; end if;
  if o.pay_status = 'paid' then
    v := case when o.pay_ref = p_payment_id then 'already' else 'duplicate' end;
  elsif o.status = 'rejected' then v := 'rejected';
  elsif coalesce(o.pay_method, '') not in ('upi', 'cash') or coalesce(o.pay_status, '') not in ('to_check', 'unpaid') then
    v := 'not_payable';
  elsif abs(coalesce(o.total, 0) - p_amount) > 0.009 then
    -- Paid a different amount than the order: leave it for staff to check.
    update public.orders set pay_ref = p_payment_id where id = o.id;
    insert into public.rzp_payments (payment_id, rzp_order_id, kind, ht_ref, phone, amount, status, note)
    values (p_payment_id, p_rzp_order_id, 'order', o.id, o.phone, p_amount, 'mismatch',
            'Paid ₹' || p_amount || ' but the order is ₹' || o.total)
    on conflict (payment_id) do update set status = 'mismatch', note = excluded.note, updated_at = now();
    return 'mismatch';
  else
    update public.orders set pay_method = 'upi', pay_status = 'paid', pay_ref = p_payment_id,
           pay_checked_at = now(), pay_checked_by = 'razorpay'
    where id = o.id;
    -- Already delivered and booked as a due (e.g. cash not collected): settle it in Credit.
    if exists (select 1 from public.credit_ledger where id = 'dlv:' || o.id) then
      insert into public.credit_ledger (id, phone, order_id, amount, type, note, created_at, extra)
      values ('pay:' || o.id, o.phone, o.id, o.total, 'credit', 'Paid online (Razorpay)', now(), '{}'::jsonb)
      on conflict (id) do nothing;
    end if;
    insert into public.rzp_payments (payment_id, rzp_order_id, kind, ht_ref, phone, amount, status)
    values (p_payment_id, p_rzp_order_id, 'order', o.id, o.phone, p_amount, 'paid')
    on conflict (payment_id) do update set status = 'paid', note = null, updated_at = now();
    return 'paid';
  end if;
  return v;
end $$;

-- 3 · Wallet top-up paid online → confirmed money + bonus. Returns: paid | already | bad_amount
create or replace function public.rzp_apply_topup(p_phone text, p_payment_id text, p_rzp_order_id text, p_amount numeric)
returns text language plpgsql security definer set search_path = '' as $$
declare v_bonus numeric; v_ok boolean; v_id text := 'topup:' || p_payment_id;
begin
  if p_phone !~ '^\d{10}$' then return 'bad_amount'; end if;
  if exists (select 1 from public.wallet_ledger where id = v_id) then return 'already'; end if;
  select true, coalesce((t->>'bonus')::numeric, 0) into v_ok, v_bonus
  from jsonb_array_elements(coalesce(cx.payments_config()->'topups', '[]')) t
  where (t->>'amount')::numeric = p_amount limit 1;
  if not coalesce(v_ok, false) then return 'bad_amount'; end if;
  insert into public.wallet_ledger (id, phone, kind, amount, status, ref, note, checked_at, checked_by)
  values (v_id, p_phone, 'topup', p_amount, 'confirmed', p_payment_id, 'Added money online', now(), 'razorpay');
  if v_bonus > 0 then
    insert into public.wallet_ledger (id, phone, kind, amount, status, ref, note, checked_at, checked_by)
    values ('bonus:' || v_id, p_phone, 'bonus', v_bonus, 'confirmed', p_payment_id, 'Top-up bonus', now(), 'razorpay')
    on conflict (id) do nothing;
  end if;
  insert into public.rzp_payments (payment_id, rzp_order_id, kind, ht_ref, phone, amount, status)
  values (p_payment_id, p_rzp_order_id, 'topup', v_id, p_phone, p_amount, 'paid')
  on conflict (payment_id) do nothing;
  return 'paid';
end $$;

-- 4 · Record a refund (or a failed one) the server made
create or replace function public.rzp_mark(p_payment_id text, p_rzp_order_id text, p_kind text, p_ref text,
                                           p_amount numeric, p_status text, p_note text)
returns void language sql security definer set search_path = '' as $$
  insert into public.rzp_payments (payment_id, rzp_order_id, kind, ht_ref, amount, status, note)
  values (p_payment_id, p_rzp_order_id, p_kind, p_ref, p_amount, p_status, p_note)
  on conflict (payment_id) do update set status = excluded.status, note = excluded.note, updated_at = now();
$$;

-- 5 · Online-paid orders that were rejected afterwards: to refund
create or replace function public.rzp_due_refunds() returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('paymentId', r.payment_id, 'orderId', r.ht_ref, 'amount', r.amount)), '[]'::jsonb)
  from public.rzp_payments r join public.orders o on o.id = r.ht_ref
  where r.kind = 'order' and r.status = 'paid' and o.status = 'rejected'
$$;

-- 6 · Payment ids the server is done with (reconcile skips them; rejected
--     orders are found by rzp_due_refunds instead)
create or replace function public.rzp_known_payments(p_since timestamptz) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(payment_id), '[]'::jsonb) from public.rzp_payments
  where created_at >= p_since - interval '1 day'
$$;

do $$ declare f text; begin
  foreach f in array array[
    'public.rzp_apply_order(text, text, text, numeric)', 'public.rzp_apply_topup(text, text, text, numeric)',
    'public.rzp_mark(text, text, text, text, numeric, text, text)', 'public.rzp_due_refunds()',
    'public.rzp_known_payments(timestamptz)'] loop
    execute 'revoke all on function ' || f || ' from public, anon, authenticated';
    execute 'grant execute on function ' || f || ' to service_role';
  end loop;
end $$;

-- 7 · Storefront learns which gateway is on
create or replace function public.payments_public_info() returns jsonb
language sql stable security definer set search_path = '' as $$
  select case when c is null then jsonb_build_object('enabled', false) else jsonb_build_object(
    'enabled',    coalesce((c->>'enabled')::boolean, false),
    'upiId',      c->>'upiId',
    'payeeName',  coalesce(c->>'payeeName', 'Homely Tiffins'),
    'startDate',  c->>'startDate',
    'strict',     cx.payments_strict(),
    'payLater',   coalesce((c->>'payLater')::boolean, true),
    'cash',       coalesce((c->>'cash')::boolean, true),
    'gateway',    nullif(c->>'gateway', ''),
    'bannerUntil', to_char(coalesce(nullif(c->>'startDate', '')::date, cx.ist_today())
                           + coalesce((c->>'bannerDays')::int, 14), 'YYYY-MM-DD'),
    'topups',     coalesce(c->'topups', '[]'::jsonb)
  ) end
  from (select cx.payments_config() c) x
$$;
grant execute on function public.payments_public_info() to anon, authenticated;
