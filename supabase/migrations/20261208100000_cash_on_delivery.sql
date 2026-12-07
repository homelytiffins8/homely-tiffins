-- Same-day payments: Cash on delivery for everyone (owner, 7 Dec 2026).
-- • Checkout: pay_method 'cash'. It waits as pay_status 'to_check' (like UPI), so
--   the credit guard keeps it out of Credit until staff tap Collected / Not collected.
-- • Collected = 'paid'. Not collected = 'unpaid' → the delivery debit goes to Credit.
-- • Customer may switch a waiting cash order to UPI (order_pay_by_upi).
-- • staff_payments_to_check also returns 'flags': customers with an earlier UPI or
--   cash order marked not received / not collected and something still due, so the
--   dashboard can mark their next order dark red.
-- cx_config 'payments'.cash = false hides cash again (missing/true = on).

alter table public.orders drop constraint if exists orders_pay_method_chk;
alter table public.orders add constraint orders_pay_method_chk
  check (pay_method is null or pay_method in ('upi', 'wallet', 'later', 'free', 'cash'));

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
    return jsonb_build_object('method', 'upi', 'status', 'to_check', 'ref', left(nullif(p_order->>'payRef', ''), 40));
  elsif m = 'cash' then
    if not coalesce((c->>'cash')::boolean, true) then
      raise exception 'INVALID_ORDER: Cash on delivery isn''t available right now — please pay by UPI';
    end if;
    return jsonb_build_object('method', 'cash', 'status', 'to_check');
  elsif m = 'wallet' then
    if not v_signed then raise exception 'INVALID_ORDER: please sign in to My Homely to pay from your Homely Wallet'; end if;
    perform pg_advisory_xact_lock(hashtext('homely-wallet:' || (select string_agg(x, ',' order by x) from unnest(v_mine) x)));
    v_bal := cx.wallet_balance(v_mine);
    if v_bal < p_total then
      raise exception 'INVALID_ORDER: your Homely Wallet has ₹% — please top up or pay by UPI', round(v_bal);
    end if;
    return jsonb_build_object('method', 'wallet', 'status', 'paid');
  elsif m = 'later' then
    st := cx.pay_later_status(p_phone, v_signed);
    if not coalesce((st->>'allowed')::boolean, false) then
      raise exception 'INVALID_ORDER: %', case st->>'reason'
        when 'sign_in' then 'please sign in to My Homely to use Pay later'
        else 'Pay later isn''t available — please pay by UPI, cash or Homely Wallet' end;
    end if;
    if st->>'reason' = 'ok' and (st->>'due')::numeric + p_total > (st->>'limit')::numeric then
      raise exception 'INVALID_ORDER: Pay later limit reached (₹% due, limit ₹%) — please pay by UPI or clear your dues',
        round((st->>'due')::numeric), round((st->>'limit')::numeric);
    end if;
    return jsonb_build_object('method', 'later', 'status', 'later');
  end if;
  raise exception 'INVALID_ORDER: unknown payment method';
end $$;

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
    'bannerUntil', to_char(coalesce(nullif(c->>'startDate', '')::date, cx.ist_today())
                           + coalesce((c->>'bannerDays')::int, 14), 'YYYY-MM-DD'),
    'topups',     coalesce(c->'topups', '[]'::jsonb)
  ) end
  from (select cx.payments_config() c) x
$$;

-- Staff: Collected / Not collected for cash, and Undo back to waiting.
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
    raise exception 'INVALID_ORDER: only UPI and cash orders can go back to waiting';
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
            case o.pay_method when 'upi' then 'Paid by UPI' when 'cash' then 'Paid in cash' else 'Paid for order' end,
            now(), '{}'::jsonb)
    on conflict (id) do nothing;
  end if;
  return (select to_jsonb(x) from public.orders x where x.id = p_order_id);
end $$;
grant execute on function public.staff_set_order_payment(text, text) to authenticated;

-- Waiting payments (UPI to check + cash to collect, any day), pending top-ups,
-- and the "last payment pending" flags.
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
    'topups', (select count(*) from public.wallet_ledger where kind = 'topup' and status = 'pending'),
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
revoke all on function public.staff_payments_to_check() from public, anon;
grant execute on function public.staff_payments_to_check() to authenticated;

-- Customer: "Pay by UPI instead" for a cash order that is still waiting.
-- Needs the order id and its phone (what the order page already has).
create or replace function public.order_pay_by_upi(p_order_id text, p_phone text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare o public.orders;
begin
  select * into o from public.orders where id = p_order_id for update;
  if o.id is null or o.phone is distinct from trim(coalesce(p_phone, '')) then raise exception 'NOT_FOUND: order'; end if;
  if o.pay_method is distinct from 'cash' or o.pay_status is distinct from 'to_check' or o.status = 'rejected'
     or o.created_at < now() - interval '3 days' then
    raise exception 'INVALID_ORDER: this order can''t be switched to UPI — please call us on 8006222000';
  end if;
  update public.orders set pay_method = 'upi', pay_ref = 'HT-' || upper(right(o.id, 6)) where id = o.id;
  return jsonb_build_object('payMethod', 'upi', 'payStatus', 'to_check', 'payRef', 'HT-' || upper(right(o.id, 6)));
end $$;
revoke all on function public.order_pay_by_upi(text, text) from public;
grant execute on function public.order_pay_by_upi(text, text) to anon, authenticated;
