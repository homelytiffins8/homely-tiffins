-- What guests may know about Homely Points: on/off and the minimum order
-- (₹, before discounts) that earns points. The cart bar, checkout and the
-- rewards art show "orders of ₹120 or more earn points" from this.
-- Nothing else from the loyalty config is exposed.

create or replace function public.loyalty_public_info()
returns jsonb
language sql
stable
security definer
set search_path to ''
as $$
  select jsonb_build_object(
    'enabled',  coalesce((c.value ->> 'enabled')::boolean, false),
    'minOrder', greatest(coalesce(nullif(c.value ->> 'minOrder', '')::numeric, 0), 0)
  )
  from (select (select value from public.cx_config where key = 'loyalty') as value) c
$$;

revoke all on function public.loyalty_public_info() from public;
grant execute on function public.loyalty_public_info() to anon, authenticated;
