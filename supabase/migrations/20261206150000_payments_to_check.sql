-- Same-day payments: everything still waiting for the owner's check, from any day.
-- UPI orders the owner hasn't marked paid / not received never become a due, so
-- they must stay on the Payments tab until someone taps a button.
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
    'topups', (select count(*) from public.wallet_ledger where kind = 'topup' and status = 'pending'));
end $$;
revoke all on function public.staff_payments_to_check() from public, anon;
grant execute on function public.staff_payments_to_check() to authenticated;
