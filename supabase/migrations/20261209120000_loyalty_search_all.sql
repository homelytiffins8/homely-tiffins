-- Loyalty tab → Customer points: search every customer, not only those with points
-- (owner, 9 Dec 2026). The list from staff_loyalty_get only holds phones with a
-- points entry or voucher, so a regular who orders as a guest (0 pts) never showed
-- up and the search looked broken. This returns up to 25 matching customers
-- (from customers + My Homely accounts) with their balance, so the UI can show
-- "0 pts · not signed in".

create or replace function public.staff_loyalty_search(p_q text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_q text := lower(btrim(coalesce(p_q, '')));
begin
  perform cx.require_staff();
  if length(v_q) < 2 then return '[]'::jsonb; end if;
  return coalesce((
    select jsonb_agg(r order by (r ->> 'balance')::int desc, (r ->> 'orders')::int desc, r ->> 'name')
    from (
      select jsonb_build_object(
        'phone', p.phone,
        'name', coalesce(c.name, a.name),
        'tower', coalesce(c.tower, a.tower), 'flat', coalesce(c.flat, a.flat),
        'orders', coalesce(c.total_orders, 0),
        'balance', coalesce((select sum(points) from public.loyalty_ledger l where l.phone = p.phone), 0),
        'vouchers', (select count(*) from public.reward_vouchers v where v.phone = p.phone and v.status = 'available'),
        'hasAccount', a.phone is not null) r
      from (select phone from public.customers union select phone from public.customer_accounts) p
      left join public.customers c on c.phone = p.phone
      left join public.customer_accounts a on a.phone = p.phone
      where strpos(lower(coalesce(c.name, a.name, '')), v_q) > 0
         or strpos(p.phone, v_q) > 0
         or strpos(lower(coalesce(c.tower, a.tower, '') || ' ' || coalesce(c.flat, a.flat, '')), v_q) > 0
      order by coalesce(c.total_orders, 0) desc
      limit 25
    ) x
  ), '[]'::jsonb);
end $$;
revoke all on function public.staff_loyalty_search(text) from public, anon;
grant execute on function public.staff_loyalty_search(text) to authenticated;
