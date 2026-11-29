-- My Orders points line (2026-11-29)
-- Each order sent to My Orders gets `signedIn` and `points`:
--   {state:'earned', points}     delivered, points actually in the history (earn + milestone − reversal)
--   {state:'soon', points}       signed in, not delivered yet, what it will earn on delivery
--   {state:'below_min', minOrder} signed in, under the minimum order
--   {state:'guest'}              placed without signing in, after the sign-in rule started
--   null                         nothing to show (loyalty off, rejected, before loyalty/rule start)

-- When the "only signed-in orders earn" rule started in this database
-- (the time migration signed_in_orders was applied here).
insert into public.cx_config (key, value)
select 'signed_in_rule_since',
       to_jsonb(coalesce(
         (select (to_timestamp(version, 'YYYYMMDDHH24MISS')::timestamp || '+00')::timestamptz  -- version is UTC
            from supabase_migrations.schema_migrations where name = 'signed_in_orders' limit 1),
         now()))
on conflict (key) do nothing;

create or replace function cx.order_points_status(o public.orders)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_cfg   jsonb := cx.loyalty_config();
  v_start timestamptz;
  v_since timestamptz;
  v_min   numeric;
  v_mode  text;
  v_pts   int;
begin
  if v_cfg is null or not coalesce((v_cfg ->> 'enabled')::boolean, false) then return null; end if;
  if o.status = 'rejected' then return null; end if;
  v_start := nullif(v_cfg ->> 'startedAt', '')::timestamptz;
  if v_start is not null and o.created_at < v_start then return null; end if;

  select coalesce(sum(points), 0)::int into v_pts from public.loyalty_ledger
  where order_id = o.id and kind in ('earn', 'milestone', 'reversal');
  if o.status = 'delivered' and v_pts > 0 then
    return jsonb_build_object('state', 'earned', 'points', v_pts);
  end if;

  if not coalesce(o.signed_in, false) then
    v_since := nullif((select value #>> '{}' from public.cx_config where key = 'signed_in_rule_since'), '')::timestamptz;
    if v_since is not null and o.created_at >= v_since then return jsonb_build_object('state', 'guest'); end if;
    return null;
  end if;

  v_min := coalesce((v_cfg ->> 'minOrder')::numeric, 0);
  if v_min > 0 and coalesce((o.extra ->> 'originalTotal')::numeric, o.total) < v_min then
    return jsonb_build_object('state', 'below_min', 'minOrder', v_min);
  end if;

  if o.status <> 'delivered' then
    -- same sums as cx.loyalty_award
    v_mode := coalesce(v_cfg -> 'earn' ->> 'mode', 'off');
    v_pts := 0;
    if v_mode = 'per_order' then
      v_pts := greatest(coalesce((v_cfg -> 'earn' ->> 'pointsPerOrder')::int, 0), 0);
    elsif v_mode = 'per_amount' and coalesce((v_cfg -> 'earn' ->> 'rupeesStep')::numeric, 0) > 0 then
      v_pts := greatest(floor(o.total / (v_cfg -> 'earn' ->> 'rupeesStep')::numeric)::int
                        * coalesce((v_cfg -> 'earn' ->> 'pointsPerStep')::int, 0), 0);
    end if;
    if v_pts > 0 then return jsonb_build_object('state', 'soon', 'points', v_pts); end if;
  end if;
  return null;
end $$;
revoke all on function cx.order_points_status(public.orders) from public, anon, authenticated;

create or replace function cx.customer_order_json(o orders)
returns jsonb
language sql
stable
set search_path = ''
as $function$
  select jsonb_build_object(
    'id', o.id,
    'date', o.date,
    'createdAt', o.created_at,
    'status', o.status,
    'total', o.total,
    'originalTotal', coalesce((o.extra ->> 'originalTotal')::numeric, o.total),
    'discount', coalesce((o.extra ->> 'discount')::numeric, 0),
    'promoLabel', o.extra ->> 'promoLabel',
    'pointsRedeemed', coalesce((o.extra ->> 'pointsRedeemed')::int, 0),
    'specialInstructions', o.extra ->> 'specialInstructions',
    'tower', o.tower,
    'flat', o.flat,
    'rated', o.extra ? 'rating',
    'signedIn', coalesce(o.signed_in, false),
    'points', cx.order_points_status(o),
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', i ->> 'id', 'name', i ->> 'name',
        'qty', coalesce((i ->> 'qty')::numeric, 1), 'price', (i ->> 'price')::numeric))
      from jsonb_array_elements(o.items) i), '[]'::jsonb)
  )
$function$;
