-- Loyalty points search: respect Customers-tab merges (owner, 9 Dec 2026).
-- A phone whose customer_identities row is merged_into another is hidden
-- (unless it still holds points/vouchers, so nothing goes missing), and its
-- orders are added to the record it was merged into.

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
        'orders', coalesce(c.total_orders, 0) + coalesce((
            select sum(mc.total_orders) from public.customer_identities ci
            join public.customer_identities d on d.merged_into = ci.id
            join public.customers mc on mc.phone = d.phone_raw
            where ci.phone_raw = p.phone and ci.merged_into is null and d.phone_raw <> p.phone), 0),
        'balance', b.balance,
        'vouchers', b.vouchers,
        'hasAccount', a.phone is not null) r
      from (select phone from public.customers union select phone from public.customer_accounts) p
      left join public.customers c on c.phone = p.phone
      left join public.customer_accounts a on a.phone = p.phone
      cross join lateral (select
          coalesce((select sum(points) from public.loyalty_ledger l where l.phone = p.phone), 0)::int balance,
          (select count(*) from public.reward_vouchers v where v.phone = p.phone and v.status = 'available')::int vouchers) b
      where (strpos(lower(coalesce(c.name, a.name, '')), v_q) > 0
          or strpos(p.phone, v_q) > 0
          or strpos(lower(coalesce(c.tower, a.tower, '') || ' ' || coalesce(c.flat, a.flat, '')), v_q) > 0)
        and (b.balance <> 0 or b.vouchers > 0 or a.phone is not null
          or not exists (select 1 from public.customer_identities ci
                         where ci.phone_raw = p.phone and ci.merged_into is not null))
      order by coalesce(c.total_orders, 0) desc
      limit 25
    ) x
  ), '[]'::jsonb);
end $$;
revoke all on function public.staff_loyalty_search(text) from public, anon;
grant execute on function public.staff_loyalty_search(text) to authenticated;
