-- ─────────────────────────────────────────────────────────────
-- Remove the manual UPI payment system (owner, 14 Dec 2026)
--   Razorpay (20261214100000_razorpay.sql) replaced the free UPI link + QR +
--   "I've paid" screen and the staff check of every UPI payment and Wallet
--   top-up. This drops what only that system used:
--     • my_wallet_topup   (customer "I've paid" for a top-up → pending entry)
--     • staff_wallet_check (staff confirm / reject a pending top-up)
--     • order_pay_by_upi  (cash order → "I've paid by UPI")
--     • pending top-ups in my_payment_options / staff_wallet_overview /
--       staff_wallet_hide / staff_payments_to_check
--     • upiId / payeeName / gateway in payments_public_info (Pay now is always Razorpay)
--   and words "UPI" → "online" in messages. pay_method 'upi' stays: it now
--   means "paid online (Razorpay)".
-- ─────────────────────────────────────────────────────────────

drop function if exists public.my_wallet_topup(numeric, text);
drop function if exists public.staff_wallet_check(text, boolean);
drop function if exists public.order_pay_by_upi(text, text);
drop index if exists public.wallet_ledger_pending_idx;

-- Storefront settings: no UPI ID any more
create or replace function public.payments_public_info() returns jsonb
language sql stable security definer set search_path = '' as $$
  select case when c is null then jsonb_build_object('enabled', false) else jsonb_build_object(
    'enabled',    coalesce((c->>'enabled')::boolean, false),
    'startDate',  c->>'startDate',
    'strict',     cx.payments_strict(),
    'payLater',   coalesce((c->>'payLater')::boolean, true),
    'cash',       coalesce((c->>'cash')::boolean, true),
    'bannerUntil', to_char(coalesce(nullif(c->>'startDate', '')::date, cx.ist_today())
                           + coalesce((c->>'bannerDays')::int, 14), 'YYYY-MM-DD'),
    'topups',     coalesce(c->'topups', '[]'::jsonb)
  ) end
  from (select cx.payments_config() c) x
$$;
grant execute on function public.payments_public_info() to anon, authenticated;

-- Checkout: Wallet balance + Pay-later status (no pending top-ups)
create or replace function public.my_payment_options() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_mine text[] := cx.my_phones(); v_phone text := cx.my_phone();
begin
  if v_phone is null then
    return jsonb_build_object('signedIn', false, 'payLater', cx.pay_later_status(null, false));
  end if;
  return jsonb_build_object(
    'signedIn', true,
    'wallet', jsonb_build_object('balance', cx.wallet_balance(v_mine)),
    'payLater', cx.pay_later_status(v_phone, true));
end $$;

-- Place order: check the chosen way to pay
create or replace function cx.payment_prepare(p_order jsonb, p_phone text, p_total numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c jsonb := cx.payments_config();
  m text := nullif(p_order->>'payMethod', '');
  v_mine text[]; v_bal numeric; st jsonb; v_signed boolean;
begin
  if c is null or not coalesce((c->>'enabled')::boolean, false) then return '{}'::jsonb; end if;
  if m is null then
    if cx.payments_strict() or not coalesce((c->>'payLater')::boolean, true) then
      raise exception 'INVALID_ORDER: please refresh the page and choose how you''ll pay';
    end if;
    return '{}'::jsonb;
  end if;
  if p_total <= 0 then return jsonb_build_object('method', 'free', 'status', 'paid'); end if;
  v_mine := cx.my_phones();
  v_signed := v_mine is not null and p_phone = any(v_mine);
  if m = 'upi' then
    -- Paid online: the server (/api/razorpay) marks it paid once Razorpay confirms.
    return jsonb_build_object('method', 'upi', 'status', 'to_check', 'ref', left(nullif(p_order->>'payRef', ''), 40));
  elsif m = 'cash' then
    if not coalesce((c->>'cash')::boolean, true) then
      raise exception 'INVALID_ORDER: Cash on delivery isn''t available right now — please pay online';
    end if;
    return jsonb_build_object('method', 'cash', 'status', 'to_check');
  elsif m = 'wallet' then
    if not v_signed then raise exception 'INVALID_ORDER: please sign in to My Homely to pay from your Homely Wallet'; end if;
    perform pg_advisory_xact_lock(hashtext('homely-wallet:' || (select string_agg(x, ',' order by x) from unnest(v_mine) x)));
    v_bal := cx.wallet_balance(v_mine);
    if v_bal < p_total then
      raise exception 'INVALID_ORDER: your Homely Wallet has ₹% — please top up or pay online', round(v_bal);
    end if;
    return jsonb_build_object('method', 'wallet', 'status', 'paid');
  elsif m = 'later' then
    st := cx.pay_later_status(p_phone, v_signed);
    if not coalesce((st->>'allowed')::boolean, false) then
      raise exception 'INVALID_ORDER: %', case st->>'reason'
        when 'sign_in' then 'please sign in to My Homely to use Pay later'
        else 'Pay later isn''t available — please pay online, by cash or Homely Wallet' end;
    end if;
    if st->>'reason' = 'ok' and (st->>'due')::numeric + p_total > (st->>'limit')::numeric then
      raise exception 'INVALID_ORDER: Pay later limit reached (₹% due, limit ₹%) — please pay online or clear your dues',
        round((st->>'due')::numeric), round((st->>'limit')::numeric);
    end if;
    return jsonb_build_object('method', 'later', 'status', 'later');
  end if;
  raise exception 'INVALID_ORDER: unknown payment method';
end $$;

-- Staff: mark an order's payment by hand (cash collected, online payment sorted out, pay-later paid)
create or replace function public.staff_set_order_payment(p_order_id text, p_status text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare o public.orders;
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  if p_status not in ('paid', 'unpaid', 'to_check', 'later') then raise exception 'INVALID_ORDER: bad status'; end if;
  select * into o from public.orders where id = p_order_id for update;
  if o.id is null then raise exception 'NOT_FOUND: order'; end if;
  if o.pay_method = 'wallet' then raise exception 'INVALID_ORDER: Wallet orders are already paid'; end if;
  if p_status = 'to_check' and o.pay_method is distinct from 'upi' and o.pay_method is distinct from 'cash' then
    raise exception 'INVALID_ORDER: only online and cash orders can go back to waiting';
  end if;
  if p_status = 'later' and o.pay_method is distinct from 'later' then raise exception 'INVALID_ORDER: only pay-later orders can go back to pay later'; end if;
  update public.orders set pay_status = p_status, pay_method = coalesce(pay_method, 'later'),
         pay_checked_at = case when p_status = 'to_check' then null else now() end,
         pay_checked_by = case when p_status = 'to_check' then null else (select auth.uid())::text end
  where id = p_order_id;
  if p_status <> 'paid' then
    delete from public.credit_ledger where id = 'pay:' || o.id;
    if o.status = 'delivered' then
      insert into public.credit_ledger (id, phone, order_id, amount, type, note, created_at, extra)
      values ('dlv:' || o.id, o.phone, o.id, o.total, 'debit',
              case when p_status <> 'unpaid' then 'Order delivered'
                   when o.pay_method = 'cash' then 'Order delivered — cash not collected'
                   else 'Order delivered — payment not received' end, now(),
              jsonb_build_object('orderDetails', (select string_agg((i->>'name') || '×' || coalesce(i->>'qty', '1'), ', ')
                                                  from jsonb_array_elements(o.items) i)))
      on conflict (id) do nothing;
    end if;
  elsif exists (select 1 from public.credit_ledger where id = 'dlv:' || o.id) then
    insert into public.credit_ledger (id, phone, order_id, amount, type, note, created_at, extra)
    values ('pay:' || o.id, o.phone, o.id, o.total, 'credit',
            case o.pay_method when 'upi' then 'Paid online' when 'cash' then 'Paid in cash' else 'Paid for order' end,
            now(), '{}'::jsonb)
    on conflict (id) do nothing;
  end if;
  return (select to_jsonb(x) from public.orders x where x.id = p_order_id);
end $$;

-- Staff: payments waiting (cash to collect, online not confirmed) + "last payment pending" flags
create or replace function public.staff_payments_to_check() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  return jsonb_build_object(
    'orders', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', o.id, 'phone', o.phone, 'customer_name', o.customer_name, 'tower', o.tower, 'flat', o.flat,
               'total', o.total, 'status', o.status, 'date', o.date, 'created_at', o.created_at,
               'pay_method', o.pay_method, 'pay_status', o.pay_status, 'pay_ref', o.pay_ref) order by o.created_at)
      from (select * from public.orders
            where pay_status = 'to_check' and status <> 'rejected'
            order by created_at limit 300) o), '[]'::jsonb),
    'flags', coalesce((
      select jsonb_agg(jsonb_build_object('phone', f.phone, 'due', f.due, 'orders', f.orders))
      from (select u.phone, cx.pay_later_due(u.phone) as due,
                   jsonb_agg(jsonb_build_object('id', u.id, 'method', u.pay_method, 'total', u.total,
                                                'date', u.date, 'created_at', u.created_at) order by u.created_at) as orders
            from public.orders u
            where u.pay_status = 'unpaid' and u.pay_method in ('upi', 'cash') and u.status <> 'rejected'
              and u.created_at >= now() - interval '180 days'
            group by u.phone) f
      where f.due > 0), '[]'::jsonb));
end $$;

-- Staff: Wallet balances (no pending top-ups)
create or replace function public.staff_wallet_overview() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  return jsonb_build_object(
    'balances', coalesce((
      select jsonb_agg(jsonb_build_object('phone', b.phone, 'balance', b.bal, 'lastDate', b.last,
               'name', c.name, 'tower', c.tower, 'flat', c.flat,
               'hidden', exists (select 1 from public.wallet_hidden h where h.phone = b.phone and h.hidden_at >= b.last))
             order by b.last desc)
      from (select phone, sum(amount) bal, max(created_at) last from public.wallet_ledger
            where status = 'confirmed' group by phone) b
      left join public.customers c on c.phone = b.phone), '[]'::jsonb));
end $$;

create or replace function public.staff_wallet_hide(p_phone text, p_hide boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_bal numeric;
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  if coalesce(p_phone, '') !~ '^\d{10}$' then raise exception 'INVALID_ORDER: enter a 10-digit phone'; end if;
  if coalesce(p_hide, true) then
    v_bal := cx.wallet_balance(array[p_phone]);
    if v_bal <> 0 then
      raise exception 'INVALID_ORDER: this Wallet still has ₹% — set it to ₹0 first', round(v_bal);
    end if;
    insert into public.wallet_hidden (phone, hidden_at, hidden_by) values (p_phone, now(), (select auth.uid())::text)
    on conflict (phone) do update set hidden_at = now(), hidden_by = excluded.hidden_by;
  else
    delete from public.wallet_hidden where phone = p_phone;
  end if;
  return public.staff_wallet_overview();
end $$;

-- Settings: drop the UPI-only keys (no-op where they don't exist)
update public.cx_config set value = value - 'upiId' - 'payeeName' - 'gateway' - 'upiIdBusiness' - 'upiIdPersonalOld'
where key = 'payments';
