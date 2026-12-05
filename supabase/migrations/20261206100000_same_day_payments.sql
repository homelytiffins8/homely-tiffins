-- ─────────────────────────────────────────────────────────────
-- Same-day payments (owner, 6 Dec 2026)
--   • Checkout: pay now by UPI (free UPI link + "I've paid", staff confirm),
--     Homely Wallet (prepaid top-ups with bonus), or Pay later (only for
--     customers the owner allows, up to a limit; everyone until the start date).
--   • orders.pay_method / pay_status — own columns, NOT in the dashboard's
--     full-row upserts (orderToRow), so staff saves can never wipe them.
--   • wallet_ledger — prepaid money, separate from credit_ledger (dues).
--   • pay_later_customers — owner's allow-list with a limit per customer.
--   • credit_ledger guard: no "Order delivered" debit for a paid order.
-- Config: cx_config 'payments'. Turning "enabled" off = old behaviour.
-- ─────────────────────────────────────────────────────────────

-- 1 · orders: payment columns
alter table public.orders
  add column if not exists pay_method text,
  add column if not exists pay_status text,
  add column if not exists pay_ref text,
  add column if not exists pay_checked_at timestamptz,
  add column if not exists pay_checked_by text;
do $$ begin
  alter table public.orders add constraint orders_pay_method_chk
    check (pay_method is null or pay_method in ('upi', 'wallet', 'later', 'free'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.orders add constraint orders_pay_status_chk
    check (pay_status is null or pay_status in ('to_check', 'paid', 'unpaid', 'later'));
exception when duplicate_object then null; end $$;

-- 2 · Homely Wallet ledger (+ = money in, − = spent)
create table if not exists public.wallet_ledger (
  id          text primary key,
  phone       text not null,
  kind        text not null check (kind in ('topup', 'bonus', 'order', 'refund', 'adjust')),
  amount      numeric not null,
  status      text not null default 'confirmed' check (status in ('pending', 'confirmed', 'rejected')),
  order_id    text,
  ref         text,
  note        text,
  created_at  timestamptz not null default now(),
  checked_at  timestamptz,
  checked_by  text
);
create index if not exists wallet_ledger_phone_idx on public.wallet_ledger (phone, created_at desc);
create index if not exists wallet_ledger_pending_idx on public.wallet_ledger (created_at) where status = 'pending';
alter table public.wallet_ledger enable row level security;
drop policy if exists wallet_ledger_staff_read on public.wallet_ledger;
create policy wallet_ledger_staff_read on public.wallet_ledger for select to authenticated using (public.is_staff());
revoke insert, update, delete on public.wallet_ledger from anon, authenticated;

-- 3 · Pay-later allow-list
create table if not exists public.pay_later_customers (
  phone         text primary key check (phone ~ '^\d{10}$'),
  enabled       boolean not null default true,
  limit_amount  numeric not null default 500 check (limit_amount >= 0),
  updated_at    timestamptz not null default now(),
  updated_by    text
);
alter table public.pay_later_customers enable row level security;
drop policy if exists pay_later_staff_read on public.pay_later_customers;
create policy pay_later_staff_read on public.pay_later_customers for select to authenticated using (public.is_staff());
revoke insert, update, delete on public.pay_later_customers from anon, authenticated;

-- 4 · Config (kept if it already exists)
insert into public.cx_config (key, value) values ('payments', jsonb_build_object(
  'enabled', true,
  'upiId', '9899799569@ptyes',
  'payeeName', 'Homely Tiffins',
  'startDate', '2026-12-14',
  'bannerDays', 14,
  'topups', jsonb_build_array(
    jsonb_build_object('amount', 500,  'bonus', 0),
    jsonb_build_object('amount', 1000, 'bonus', 20),
    jsonb_build_object('amount', 2000, 'bonus', 50))
)) on conflict (key) do nothing;

-- ── helpers ──
create or replace function cx.payments_config() returns jsonb
language sql stable security definer set search_path = '' as $$
  select value from public.cx_config where key = 'payments'
$$;

create or replace function cx.ist_today() returns date
language sql stable set search_path = '' as $$ select (now() at time zone 'Asia/Kolkata')::date $$;

-- true once checkout must be paid (start date reached)
create or replace function cx.payments_strict() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((c->>'enabled')::boolean, false)
     and cx.ist_today() >= coalesce(nullif(c->>'startDate', '')::date, 'infinity'::date)
  from (select cx.payments_config() c) x
$$;

create or replace function cx.wallet_balance(p_phones text[]) returns numeric
language sql stable security definer set search_path = '' as $$
  select coalesce(sum(amount), 0) from public.wallet_ledger
  where phone = any(coalesce(p_phones, '{}')) and status = 'confirmed'
$$;

-- What the customer owes: credit ledger balance + undelivered pay-later orders
create or replace function cx.pay_later_due(p_phone text) returns numeric
language sql stable security definer set search_path = '' as $$
  select coalesce((select sum(case when type = 'debit' then amount else -amount end)
                   from public.credit_ledger where phone = p_phone), 0)
       + coalesce((select sum(total) from public.orders
                   where phone = p_phone and pay_status in ('later', 'unpaid')
                     and status not in ('delivered', 'rejected')), 0)
$$;

-- { allowed, reason, limit, due } — reason: off | before_start | sign_in | not_allowed | ok
create or replace function cx.pay_later_status(p_phone text, p_signed_in boolean) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare c jsonb := cx.payments_config(); r public.pay_later_customers; v_due numeric;
begin
  if c is null or not coalesce((c->>'enabled')::boolean, false) then
    return jsonb_build_object('allowed', true, 'reason', 'off');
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

-- ── public: what the storefront needs (anon) ──
create or replace function public.payments_public_info() returns jsonb
language sql stable security definer set search_path = '' as $$
  select case when c is null then jsonb_build_object('enabled', false) else jsonb_build_object(
    'enabled',    coalesce((c->>'enabled')::boolean, false),
    'upiId',      c->>'upiId',
    'payeeName',  coalesce(c->>'payeeName', 'Homely Tiffins'),
    'startDate',  c->>'startDate',
    'strict',     cx.payments_strict(),
    'bannerUntil', to_char(coalesce(nullif(c->>'startDate', '')::date, cx.ist_today())
                           + coalesce((c->>'bannerDays')::int, 14), 'YYYY-MM-DD'),
    'topups',     coalesce(c->'topups', '[]'::jsonb)
  ) end
  from (select cx.payments_config() c) x
$$;
grant execute on function public.payments_public_info() to anon, authenticated;

-- ── customer: wallet + pay-later options for checkout ──
create or replace function public.my_payment_options() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_mine text[] := cx.my_phones(); v_phone text := cx.my_phone();
begin
  if v_phone is null then
    return jsonb_build_object('signedIn', false, 'payLater', cx.pay_later_status(null, false));
  end if;
  return jsonb_build_object(
    'signedIn', true,
    'wallet', jsonb_build_object(
      'balance', cx.wallet_balance(v_mine),
      'pending', coalesce((select sum(amount) from public.wallet_ledger
                           where phone = any(v_mine) and status = 'pending' and kind = 'topup'), 0)),
    'payLater', cx.pay_later_status(v_phone, true));
end $$;
grant execute on function public.my_payment_options() to anon, authenticated;

create or replace function public.my_wallet() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_mine text[];
begin
  perform cx.require_customer();
  v_mine := cx.my_phones();
  return jsonb_build_object(
    'balance', cx.wallet_balance(v_mine),
    'entries', coalesce((
      select jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'amount', amount, 'status', status,
               'orderId', order_id, 'ref', ref, 'note', note, 'date', created_at) order by created_at desc)
      from (select * from public.wallet_ledger where phone = any(v_mine)
            order by created_at desc limit 60) w), '[]'::jsonb),
    'payLater', cx.pay_later_status(cx.my_phone(), true));
end $$;
grant execute on function public.my_wallet() to authenticated;

-- Customer says "I've paid" for a top-up → pending until staff confirm
create or replace function public.my_wallet_topup(p_amount numeric, p_ref text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_phone text := cx.require_customer(); c jsonb := cx.payments_config(); v_id text; v_ok boolean;
begin
  if c is null or not coalesce((c->>'enabled')::boolean, false) then
    raise exception 'INVALID_ORDER: Homely Wallet is not available right now';
  end if;
  select exists (select 1 from jsonb_array_elements(coalesce(c->'topups', '[]')) t
                 where (t->>'amount')::numeric = p_amount) into v_ok;
  if not v_ok then raise exception 'INVALID_ORDER: choose one of the top-up amounts'; end if;
  if coalesce(p_ref, '') !~ '^[A-Z0-9-]{4,24}$' then raise exception 'INVALID_ORDER: invalid payment reference'; end if;
  if (select count(*) from public.wallet_ledger where phone = any(cx.my_phones())
        and status = 'pending' and kind = 'topup') >= 3 then
    raise exception 'INVALID_ORDER: you already have 3 top-ups waiting to be checked — please wait a few minutes';
  end if;
  v_id := 'topup:' || p_ref;
  insert into public.wallet_ledger (id, phone, kind, amount, status, ref, note)
  values (v_id, v_phone, 'topup', p_amount, 'pending', p_ref, 'Added money by UPI')
  on conflict (id) do nothing;
  return jsonb_build_object('id', v_id, 'status', 'pending');
end $$;
grant execute on function public.my_wallet_topup(numeric, text) to authenticated;

-- ── place_order hooks ──
-- Before the insert: checks the chosen way to pay (raises if not allowed).
create or replace function cx.payment_prepare(p_order jsonb, p_phone text, p_total numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c jsonb := cx.payments_config();
  m text := nullif(p_order->>'payMethod', '');
  v_mine text[]; v_bal numeric; st jsonb; v_signed boolean;
begin
  if c is null or not coalesce((c->>'enabled')::boolean, false) then return '{}'::jsonb; end if;
  if m is null then
    if cx.payments_strict() then
      raise exception 'INVALID_ORDER: please refresh the page and choose how you''ll pay';
    end if;
    return '{}'::jsonb; -- old app version before the start date: as before (credit on delivery)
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

-- After the insert: stores the payment and takes Wallet money.
create or replace function cx.payment_apply(p_order_id text, p_phone text, p_total numeric, p_pay jsonb) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if p_pay is null or p_pay = '{}'::jsonb then return; end if;
  update public.orders set pay_method = p_pay->>'method', pay_status = p_pay->>'status', pay_ref = p_pay->>'ref'
  where id = p_order_id;
  if p_pay->>'method' = 'wallet' then
    insert into public.wallet_ledger (id, phone, kind, amount, status, order_id, note)
    values ('order:' || p_order_id, p_phone, 'order', -p_total, 'confirmed', p_order_id, 'Paid for order')
    on conflict (id) do nothing;
  end if;
end $$;

-- Patch place_order: declare v_pay, check before the insert, apply after it.
do $$
declare src text; body text;
begin
  select pg_get_functiondef('public.place_order(jsonb)'::regprocedure) into src;
  if position('cx.payment_prepare' in src) > 0 then return; end if;
  body := src;
  body := regexp_replace(body, '(\n\s*v_sides_total\s+numeric := 0;)', E'\\1\n  v_pay              jsonb;');
  body := regexp_replace(body, '(\n\s*insert into public\.orders \()',
            E'\n  v_pay := cx.payment_prepare(p_order, v_phone, v_final_total);\n\\1');
  body := regexp_replace(body, '(\n\s*if v_phone = any\(coalesce\(cx\.my_phones\(\), ''\{\}''::text\[\]\)\) then\s*\n\s*update public\.orders set signed_in = true)',
            E'\n  perform cx.payment_apply(v_inserted_id, v_phone, v_final_total, v_pay);\n\\1');
  if position('cx.payment_prepare' in body) = 0 or position('cx.payment_apply' in body) = 0
     or position('v_pay              jsonb' in body) = 0 then
    raise exception 'place_order patch did not apply';
  end if;
  execute body;
end $$;

-- ── Wallet refund when a Wallet-paid order is rejected ──
create or replace function cx.trg_wallet_refund() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  begin
    if new.status = 'rejected' and old.status is distinct from 'rejected' and new.pay_method = 'wallet' then
      insert into public.wallet_ledger (id, phone, kind, amount, status, order_id, note)
      select 'refund:' || new.id, w.phone, 'refund', -w.amount, 'confirmed', new.id, 'Refund: order not accepted'
      from public.wallet_ledger w where w.id = 'order:' || new.id
      on conflict (id) do nothing;
    end if;
  exception when others then
    perform cx.log_error(null, new.id, 'wallet_refund_trigger', sqlerrm);
  end;
  return new;
end $$;
drop trigger if exists wallet_refund_on_reject on public.orders;
create trigger wallet_refund_on_reject after update of status on public.orders
  for each row execute function cx.trg_wallet_refund();

-- ── Credit guard: a paid (or being-checked) order never becomes a due ──
create or replace function cx.trg_credit_paid_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.id like 'dlv:%' and new.order_id is not null
     and exists (select 1 from public.orders o where o.id = new.order_id and o.pay_status in ('paid', 'to_check')) then
    return null; -- skip: nothing is owed for this order
  end if;
  return new;
end $$;
drop trigger if exists credit_paid_guard on public.credit_ledger;
create trigger credit_paid_guard before insert on public.credit_ledger
  for each row execute function cx.trg_credit_paid_guard();

-- ── Staff: confirm a UPI payment / mark not received ──
create or replace function public.staff_set_order_payment(p_order_id text, p_status text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare o public.orders;
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  if p_status not in ('paid', 'unpaid') then raise exception 'INVALID_ORDER: bad status'; end if;
  select * into o from public.orders where id = p_order_id for update;
  if o.id is null then raise exception 'NOT_FOUND: order'; end if;
  if o.pay_method = 'wallet' then raise exception 'INVALID_ORDER: Wallet orders are already paid'; end if;
  update public.orders set pay_status = p_status, pay_method = coalesce(pay_method, 'later'),
         pay_checked_at = now(), pay_checked_by = (select auth.uid())::text
  where id = p_order_id;
  if p_status = 'unpaid' then
    delete from public.credit_ledger where id = 'pay:' || o.id;
    if o.status = 'delivered' then
      insert into public.credit_ledger (id, phone, order_id, amount, type, note, created_at, extra)
      values ('dlv:' || o.id, o.phone, o.id, o.total, 'debit', 'Order delivered — payment not received', now(),
              jsonb_build_object('orderDetails', (select string_agg((i->>'name') || '×' || coalesce(i->>'qty', '1'), ', ')
                                                  from jsonb_array_elements(o.items) i)))
      on conflict (id) do nothing;
    end if;
  elsif exists (select 1 from public.credit_ledger where id = 'dlv:' || o.id) then
    insert into public.credit_ledger (id, phone, order_id, amount, type, note, created_at, extra)
    values ('pay:' || o.id, o.phone, o.id, o.total, 'credit',
            case when o.pay_method = 'upi' then 'Paid by UPI' else 'Paid for order' end, now(), '{}'::jsonb)
    on conflict (id) do nothing;
  end if;
  return (select to_jsonb(x) from public.orders x where x.id = p_order_id);
end $$;
grant execute on function public.staff_set_order_payment(text, text) to authenticated;

-- ── Staff: wallet ──
create or replace function public.staff_wallet_overview() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  return jsonb_build_object(
    'pending', coalesce((
      select jsonb_agg(jsonb_build_object('id', w.id, 'phone', w.phone, 'amount', w.amount, 'ref', w.ref,
               'date', w.created_at, 'name', c.name, 'tower', c.tower, 'flat', c.flat,
               'bonus', coalesce((select (t->>'bonus')::numeric from jsonb_array_elements(coalesce(cx.payments_config()->'topups', '[]')) t
                                  where (t->>'amount')::numeric = w.amount limit 1), 0)) order by w.created_at)
      from public.wallet_ledger w left join public.customers c on c.phone = w.phone
      where w.status = 'pending'), '[]'::jsonb),
    'balances', coalesce((
      select jsonb_agg(jsonb_build_object('phone', b.phone, 'balance', b.bal, 'lastDate', b.last,
               'name', c.name, 'tower', c.tower, 'flat', c.flat) order by b.last desc)
      from (select phone, sum(amount) bal, max(created_at) last from public.wallet_ledger
            where status = 'confirmed' group by phone) b
      left join public.customers c on c.phone = b.phone), '[]'::jsonb));
end $$;
grant execute on function public.staff_wallet_overview() to authenticated;

create or replace function public.staff_wallet_check(p_id text, p_ok boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare w public.wallet_ledger; v_bonus numeric;
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  select * into w from public.wallet_ledger where id = p_id for update;
  if w.id is null or w.kind <> 'topup' then raise exception 'NOT_FOUND: top-up'; end if;
  if w.status <> 'pending' then return jsonb_build_object('id', w.id, 'status', w.status); end if;
  update public.wallet_ledger set status = case when p_ok then 'confirmed' else 'rejected' end,
         checked_at = now(), checked_by = (select auth.uid())::text where id = p_id;
  if p_ok then
    select (t->>'bonus')::numeric into v_bonus from jsonb_array_elements(coalesce(cx.payments_config()->'topups', '[]')) t
    where (t->>'amount')::numeric = w.amount limit 1;
    if coalesce(v_bonus, 0) > 0 then
      insert into public.wallet_ledger (id, phone, kind, amount, status, ref, note, checked_at, checked_by)
      values ('bonus:' || w.id, w.phone, 'bonus', v_bonus, 'confirmed', w.ref, 'Top-up bonus', now(), (select auth.uid())::text)
      on conflict (id) do nothing;
    end if;
  end if;
  return jsonb_build_object('id', w.id, 'status', case when p_ok then 'confirmed' else 'rejected' end);
end $$;
grant execute on function public.staff_wallet_check(text, boolean) to authenticated;

-- Owner adds/removes Wallet money by hand (e.g. cash top-up)
create or replace function public.staff_wallet_adjust(p_phone text, p_amount numeric, p_note text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_id text := 'adj:' || gen_random_uuid()::text;
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  if coalesce(p_phone, '') !~ '^\d{10}$' then raise exception 'INVALID_ORDER: enter a 10-digit phone'; end if;
  if coalesce(p_amount, 0) = 0 or abs(p_amount) > 50000 then raise exception 'INVALID_ORDER: bad amount'; end if;
  insert into public.wallet_ledger (id, phone, kind, amount, status, note, checked_at, checked_by)
  values (v_id, p_phone, 'adjust', p_amount, 'confirmed', left(coalesce(nullif(trim(p_note), ''), 'Added by Homely'), 200),
          now(), (select auth.uid())::text);
  return jsonb_build_object('id', v_id, 'balance', cx.wallet_balance(array[p_phone]));
end $$;
grant execute on function public.staff_wallet_adjust(text, numeric, text) to authenticated;

-- ── Staff: pay-later allow-list ──
create or replace function public.staff_pay_later_list() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('phone', p.phone, 'enabled', p.enabled, 'limit', p.limit_amount,
             'due', cx.pay_later_due(p.phone), 'name', c.name, 'tower', c.tower, 'flat', c.flat)
           order by p.enabled desc, c.name nulls last)
    from public.pay_later_customers p left join public.customers c on c.phone = p.phone), '[]'::jsonb);
end $$;
grant execute on function public.staff_pay_later_list() to authenticated;

create or replace function public.staff_pay_later_set(p_phone text, p_enabled boolean, p_limit numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  if coalesce(p_phone, '') !~ '^\d{10}$' then raise exception 'INVALID_ORDER: enter a 10-digit phone'; end if;
  if p_limit is null or p_limit < 0 or p_limit > 100000 then raise exception 'INVALID_ORDER: bad limit'; end if;
  insert into public.pay_later_customers (phone, enabled, limit_amount, updated_at, updated_by)
  values (p_phone, coalesce(p_enabled, true), p_limit, now(), (select auth.uid())::text)
  on conflict (phone) do update set enabled = excluded.enabled, limit_amount = excluded.limit_amount,
    updated_at = now(), updated_by = excluded.updated_by;
  return public.staff_pay_later_list();
end $$;
grant execute on function public.staff_pay_later_set(text, boolean, numeric) to authenticated;

-- ── My Orders: payment on each order ──
do $$
declare src text;
begin
  select pg_get_functiondef('cx.customer_order_json(public.orders)'::regprocedure) into src;
  if position('payStatus' in src) > 0 then return; end if;
  src := replace(src, '''signedIn'', coalesce(o.signed_in, false),',
                 '''signedIn'', coalesce(o.signed_in, false),' || E'\n    ''payMethod'', o.pay_method,\n    ''payStatus'', o.pay_status,');
  if position('payStatus' in src) = 0 then raise exception 'customer_order_json patch did not apply'; end if;
  execute src;
end $$;

-- Lock down: helpers are internal, RPCs check the caller themselves
revoke execute on function cx.payment_prepare(jsonb, text, numeric), cx.payment_apply(text, text, numeric, jsonb),
  cx.pay_later_status(text, boolean), cx.pay_later_due(text), cx.wallet_balance(text[]) from public, anon, authenticated;
