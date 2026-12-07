-- Payments tab: remove customers from the two lists (owner, 8 Dec 2026).
-- • Pay later: staff_pay_later_remove deletes the row (dues stay in Credit).
-- • Wallets: the list is built from wallet_ledger (customers' money), so it is
--   never deleted. staff_wallet_hide hides a ₹0 wallet; any later Wallet entry
--   (a new top-up) brings it back. staff_wallet_overview marks hidden rows.

create or replace function public.staff_pay_later_remove(p_phone text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  delete from public.pay_later_customers where phone = p_phone;
  return public.staff_pay_later_list();
end $$;
revoke all on function public.staff_pay_later_remove(text) from public, anon;
grant execute on function public.staff_pay_later_remove(text) to authenticated;

create table if not exists public.wallet_hidden (
  phone      text primary key,
  hidden_at  timestamptz not null default now(),
  hidden_by  text
);
alter table public.wallet_hidden enable row level security;
revoke all on public.wallet_hidden from anon, authenticated;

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
    if exists (select 1 from public.wallet_ledger where phone = p_phone and status = 'pending') then
      raise exception 'INVALID_ORDER: this customer has a top-up waiting to be checked';
    end if;
    insert into public.wallet_hidden (phone, hidden_at, hidden_by) values (p_phone, now(), (select auth.uid())::text)
    on conflict (phone) do update set hidden_at = now(), hidden_by = excluded.hidden_by;
  else
    delete from public.wallet_hidden where phone = p_phone;
  end if;
  return public.staff_wallet_overview();
end $$;
revoke all on function public.staff_wallet_hide(text, boolean) from public, anon;
grant execute on function public.staff_wallet_hide(text, boolean) to authenticated;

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
               'name', c.name, 'tower', c.tower, 'flat', c.flat,
               'hidden', exists (select 1 from public.wallet_hidden h where h.phone = b.phone and h.hidden_at >= b.last))
             order by b.last desc)
      from (select phone, sum(amount) bal, max(created_at) last from public.wallet_ledger
            where status = 'confirmed' group by phone) b
      left join public.customers c on c.phone = b.phone), '[]'::jsonb));
end $$;
grant execute on function public.staff_wallet_overview() to authenticated;
