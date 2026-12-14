-- Same-day payments: a master switch for Pay later.
-- cx_config 'payments'.payLater = false stops Pay later for EVERYONE (also people
-- on the pay-later list, and also before the start date). Missing/true = as before.
-- Orders already placed on Pay later are not touched.

create or replace function cx.pay_later_status(p_phone text, p_signed_in boolean) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare c jsonb := cx.payments_config(); r public.pay_later_customers; v_due numeric;
begin
  if c is null or not coalesce((c->>'enabled')::boolean, false) then
    return jsonb_build_object('allowed', true, 'reason', 'off');
  end if;
  if not coalesce((c->>'payLater')::boolean, true) then
    return jsonb_build_object('allowed', false, 'reason', 'stopped');
  end if;
  if not cx.payments_strict() then
    return jsonb_build_object('allowed', true, 'reason', 'before_start', 'until', c->>'startDate');
  end if;
  if not coalesce(p_signed_in, false) then
    return jsonb_build_object('allowed', false, 'reason', 'sign_in');
  end if;
  select * into r from public.pay_later_customers where phone = p_phone;
  if r.phone is null or not r.enabled then
    return jsonb_build_object('allowed', false, 'reason', 'not_allowed');
  end if;
  v_due := cx.pay_later_due(p_phone);
  return jsonb_build_object('allowed', true, 'reason', 'ok', 'limit', r.limit_amount, 'due', v_due,
                            'left', greatest(r.limit_amount - v_due, 0));
end $$;

-- An order with no payment choice (an old, un-refreshed page) used to be allowed
-- before the start date — it would become a due on delivery, i.e. Pay later.
-- Refuse it too while Pay later is stopped.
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
        else 'Pay later isn''t available — please pay by UPI or Homely Wallet' end;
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
    'bannerUntil', to_char(coalesce(nullif(c->>'startDate', '')::date, cx.ist_today())
                           + coalesce((c->>'bannerDays')::int, 14), 'YYYY-MM-DD'),
    'topups',     coalesce(c->'topups', '[]'::jsonb)
  ) end
  from (select cx.payments_config() c) x
$$;
