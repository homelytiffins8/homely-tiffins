-- Same-day payments: let staff undo a mistaken "Mark paid" / "Not received".
-- staff_set_order_payment now also accepts 'to_check' (UPI orders) and 'later'
-- (pay-later orders); both clear the payment the same way 'unpaid' does.
create or replace function public.staff_set_order_payment(p_order_id text, p_status text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare o public.orders;
begin
  if not public.is_staff() then raise exception 'NOT_AUTHORIZED' using errcode = '42501'; end if;
  if p_status not in ('paid', 'unpaid', 'to_check', 'later') then raise exception 'INVALID_ORDER: bad status'; end if;
  select * into o from public.orders where id = p_order_id for update;
  if o.id is null then raise exception 'NOT_FOUND: order'; end if;
  if o.pay_method = 'wallet' then raise exception 'INVALID_ORDER: Wallet orders are already paid'; end if;
  if p_status = 'to_check' and o.pay_method is distinct from 'upi' then raise exception 'INVALID_ORDER: only UPI orders can go back to checking'; end if;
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
              case when p_status = 'unpaid' then 'Order delivered — payment not received' else 'Order delivered' end, now(),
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
