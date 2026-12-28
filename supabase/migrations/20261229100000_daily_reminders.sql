-- Daily WhatsApp reminders for inactive customers: ONE list shared by two senders
-- ('phone' = someone at home, 'claude' = Claude on the owner's laptop).
--
-- The list is never stored. It is worked out fresh from today's date, today's menu and today's
-- orders every time it is read, so any number of days without activity leaves nothing stale and
-- no backlog. Only what somebody actually did (opened / sent / skipped) is saved, per IST day.
-- Nothing here sends a message.

create table if not exists public.reminder_log (
  id bigserial primary key,
  send_date date not null,
  customer_id uuid not null references public.customer_identities(id) on delete cascade,
  sender text not null check (sender in ('phone','claude')),
  -- opened = WhatsApp was opened but nobody confirmed yet (treated as "maybe sent")
  status text not null check (status in ('opened','sent','skipped')),
  message text, dish text, basis text, days_since int,
  contact_id bigint, acted_by text,
  opened_at timestamptz not null default now(), acted_at timestamptz,
  unique (send_date, customer_id)
);
create index if not exists reminder_log_cust_idx on public.reminder_log(customer_id, send_date desc);

create table if not exists public.reminder_optout (
  customer_id uuid primary key references public.customer_identities(id) on delete cascade,
  reason text not null check (reason in ('not_on_whatsapp','asked_to_stop','excluded')),
  added_by text, added_at timestamptz not null default now()
);
alter table public.reminder_log enable row level security;
alter table public.reminder_optout enable row level security;
revoke all on public.reminder_log, public.reminder_optout from public, anon, authenticated;

insert into public.cx_config(key, value)
values ('reminders', '{"mode":"phone","limit":24,"phoneShare":8,"gapDays":10,"maxNoReply":3,"dinnerHour":15}'::jsonb)
on conflict (key) do nothing;

-- settings + who sends today (a "today only" change ends by itself at midnight IST)
create or replace function cx.reminder_cfg() returns jsonb
language sql stable security definer set search_path = '' as $$
  select v || jsonb_build_object('today_mode',
    case when v->'override'->>'date' = cx.today_ist()::text then v->'override'->>'mode' else v->>'mode' end)
  from (select '{"mode":"phone","limit":24,"phoneShare":8,"gapDays":10,"maxNoReply":3,"dinnerHour":15}'::jsonb
               || coalesce((select value from public.cx_config where key = 'reminders'), '{}'::jsonb) v) s
$$;

-- today's menu only (the latest one published for today). "dinner" = published at or after
-- dinnerHour; it only changes the hint on screen, dishes are matched against any menu of today
create or replace function cx.reminder_menu() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare p record; v_dinner boolean; v_ids jsonb; v_main text;
begin
  select id, published_at at time zone 'Asia/Kolkata' as at_ist, service_date into p
  from public.menu_publications where service_date = cx.today_ist() order by published_at desc, id desc limit 1;
  if p.id is null then return jsonb_build_object('published', false, 'dinner', false, 'ids', '[]'::jsonb); end if;
  v_dinner := p.at_ist::date = p.service_date and extract(hour from p.at_ist) >= (cx.reminder_cfg()->>'dinnerHour')::int;
  with d as (
    select distinct dc.id, dc.canonical_name nm, dc.category cat, m.role, m.premium
    from public.menu_publication_dishes m join public.dish_catalog dc on dc.id = cx.canon_dish(m.dish_id)
    where m.publication_id = p.id and dc.deleted_at is null
      and dc.canonical_name !~* '^\s*(no|na|n/a|none|nil|dinner|lunch|not available|-+)\s*$')
  select coalesce(jsonb_agg(distinct d.id), '[]'::jsonb),
         (array_agg(d.nm order by (d.cat = 'sabji') desc, d.premium, d.nm) filter (where d.role = 'sabji'))[1]
    into v_ids, v_main from d;
  return jsonb_build_object('published', true, 'dinner', v_dinner, 'published_at', p.at_ist, 'ids', v_ids, 'main', v_main);
end $$;

create or replace function cx.reminder_message(p_name text, p_tower text, p_dish text, p_basis text, p_main text) returns text
language plpgsql immutable set search_path = '' as $$
declare
  n text := initcap(substring(coalesce(p_name,'') from '[[:alpha:]]{2,}'));
  hi text; t text := coalesce(nullif(trim(p_tower),''), 'ghar');
  foot text := E'\nOrder karein 👉 homelytiffins.com/?from=yaad\n— Homely Tiffins 🏠';
begin
  hi := case when n is null then 'Namaste ji' else n || ' ji' end;
  if p_basis = 'confirmed' then
    return hi || ', aaj aapka favourite ' || p_dish || E' bana hai! 😋\nGaram garam ' || t || ' tak pahuncha denge.' || foot;
  elsif p_basis = 'most_delivered' then
    return hi || ', aaj ' || p_dish || E' bana hai, jo aap aksar mangwate hain 😋\nGaram garam ' || t || ' tak pahuncha denge.' || foot;
  end if;
  return hi || E', aapko yaad kar rahe hain! 🥹\n'
    || case when p_main is null then 'Aaj ka menu ready hai.' else 'Aaj ' || p_main || ' bana hai.' end || foot;
end $$;

-- every customer 7+ days quiet, with the reason they are held back today (null = can be messaged)
create or replace function cx.reminder_pool() returns table(
  customer_id uuid, name text, tower text, phone text, days_since int, orders int, dish text, basis text,
  message text, skip text, rnk bigint)
language plpgsql stable security definer set search_path = '' as $$
#variable_conflict use_column
declare v_today date := cx.today_ist(); c jsonb := cx.reminder_cfg(); m jsonb := cx.reminder_menu(); v_ids uuid[];
begin
  v_ids := array(select jsonb_array_elements_text(m->'ids')::uuid);
  return query
  with ident as materialized (
    select i.id, case when i.merged_into is null then i.id else cx.root_of(i.id) end root, i.phone_norm from public.customer_identities i
  ), base as materialized (
    select i.id, i.display_name, i.tower, i.phone_norm, a.last_delivered_date ld, v_today - a.last_delivered_date ds,
           a.delivered_orders::int n, a.net_spend
    from public.customer_identities i join public.customer_analysis a on a.customer_id = i.id
    where i.merged_into is null and a.last_delivered_date <= v_today - 7
  ), recent as (
    select distinct d.root from public.orders o join ident d on d.phone_norm = cx.norm_phone(o.phone)
    where o.created_at >= (v_today - 6)::timestamp at time zone 'Asia/Kolkata' and o.status <> 'rejected'
  ), contacted as (
    select d.root, max((l.contacted_at at time zone 'Asia/Kolkata')::date) dt, max(l.next_follow_up) fu
    from public.contact_log l join ident d on d.id = l.customer_id where l.removed_at is null group by 1
  ), rem as (
    select d.root, max(r.send_date) filter (where r.status in ('opened','sent')) dt,
           array_agg(r.send_date) filter (where r.status = 'sent') sent
    from public.reminder_log r join ident d on d.id = r.customer_id group by 1
  ), today_log as (
    select distinct d.root from public.reminder_log r join ident d on d.id = r.customer_id where r.send_date = v_today
  ), opt as (
    select distinct d.root from public.reminder_optout r join ident d on d.id = r.customer_id
  ), compl as (
    select distinct d.root from public.customer_feedback f join ident d on d.id = f.customer_id
    where f.kind = 'complaint' and f.status = 'open' and f.removed_at is null
  ), prefs as (
    select p.customer_id, p.field, p.value from public.customer_prefs_current p
    where p.field in ('fav_dishes','fav_sides','disliked_dishes','away_until','follow_up_date')
  ), pd as (
    select p.customer_id, p.field, cx.canon_dish((e->>'dish_id')::uuid) dish_id
    from prefs p cross join lateral jsonb_array_elements(case when jsonb_typeof(p.value) = 'array' then p.value else '[]'::jsonb end) e
    where p.field in ('fav_dishes','fav_sides','disliked_dishes') and e->>'dish_id' is not null
  ), hits as (
    select distinct on (x.customer_id) x.customer_id, dc.canonical_name nm, x.b
    from (
      select pd.customer_id, pd.dish_id, 'confirmed' b, case pd.field when 'fav_dishes' then 1 else 3 end o, 0 cnt from pd where pd.field in ('fav_dishes','fav_sides')
      union all
      select s.customer_id, s.dish_id, 'most_delivered', 2, s.delivered_orders::int from public.customer_dish_stats s
      where s.win = 'lifetime' and s.role_group = 'main' and s.delivered_orders >= 2
    ) x join public.dish_catalog dc on dc.id = x.dish_id
    where x.dish_id = any(v_ids)
      and not exists (select 1 from pd q where q.customer_id = x.customer_id and q.field = 'disliked_dishes' and q.dish_id = x.dish_id)
    order by x.customer_id, x.o, x.cnt desc, dc.canonical_name
  ), rowsx as (
    select b.*, h.nm, h.b basis,
      case
        when opt.root is not null then 'opted_out'
        when b.phone_norm !~ '^[6-9][0-9]{9}$' then 'bad_number'
        when recent.root is not null then 'ordered'
        when tl.root is not null then 'done_today'
        when greatest(ct.dt, rem.dt) > v_today - (c->>'gapDays')::int then 'recently_messaged'
        when compl.root is not null then 'complaint'
        when greatest(ct.fu, (select max(nullif(p.value #>> '{}','')::date) from prefs p where p.customer_id = b.id and p.field in ('away_until','follow_up_date'))) >= v_today then 'away'
        when (select count(*) from unnest(rem.sent) s where s > b.ld) >= (c->>'maxNoReply')::int then 'no_response'
      end sk
    from base b
    left join hits h on h.customer_id = b.id left join opt on opt.root = b.id left join recent on recent.root = b.id
    left join today_log tl on tl.root = b.id left join contacted ct on ct.root = b.id left join rem on rem.root = b.id
    left join compl on compl.root = b.id
  )
  select r.id, r.display_name, r.tower, r.phone_norm, r.ds, r.n, r.nm, coalesce(r.basis,'general'),
    cx.reminder_message(r.display_name, r.tower, r.nm, coalesce(r.basis,'general'), m->>'main'),
    r.sk,
    row_number() over (partition by r.sk is null order by case r.basis when 'confirmed' then 1 when 'most_delivered' then 2 else 3 end,
      (r.n >= 4) desc, (r.ds <= 30) desc, r.net_spend desc nulls last, r.id)
  from rowsx r;
end $$;

-- today's list for both senders
create or replace function cx.reminder_state() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_today date := cx.today_ist(); c jsonb := cx.reminder_cfg(); m jsonb := cx.reminder_menu(); v_mode text := c->>'today_mode';
  v_done int; v_phone_done int; v_left int; v_quota int; v_items jsonb; v_skips jsonb; v_open jsonb; v_sent jsonb;
begin
  select count(*) filter (where status in ('opened','sent')), count(*) filter (where status in ('opened','sent') and sender = 'phone')
    into v_done, v_phone_done from public.reminder_log where send_date = v_today;
  v_left := case when (m->>'published')::boolean then greatest(0, (c->>'limit')::int - v_done) else 0 end;
  v_quota := case v_mode when 'phone' then v_left when 'claude' then 0 else greatest(0, (c->>'phoneShare')::int - v_phone_done) end;
  with p as materialized (select * from cx.reminder_pool()),
  l as (select p.*, row_number() over (order by p.rnk) k from p where p.skip is null order by p.rnk limit v_left)
  select coalesce((select jsonb_agg(jsonb_build_object('id', l.customer_id, 'name', l.name, 'tower', l.tower, 'phone', l.phone, 'days', l.days_since,
             'orders', l.orders, 'dish', l.dish, 'basis', l.basis, 'message', l.message,
             'sender', case when l.k <= v_quota then 'phone' else 'claude' end) order by l.k) from l), '[]'::jsonb),
         coalesce((select jsonb_object_agg(s.skip, s.n) from (select p.skip, count(*) n from p where p.skip is not null group by 1) s), '{}'::jsonb)
         || jsonb_build_object('waiting', (select count(*) from p where p.skip is null) - (select count(*) from l))
    into v_items, v_skips;
  select coalesce(jsonb_agg(jsonb_build_object('id', r.customer_id, 'name', i.display_name, 'tower', i.tower, 'phone', i.phone_norm, 'days', r.days_since,
           'dish', r.dish, 'basis', r.basis, 'message', r.message, 'sender', r.sender) order by r.opened_at) filter (where r.status = 'opened'), '[]'),
         coalesce(jsonb_agg(jsonb_build_object('id', r.customer_id, 'name', i.display_name, 'tower', i.tower, 'sender', r.sender, 'at', r.acted_at) order by r.acted_at desc) filter (where r.status = 'sent'), '[]')
    into v_open, v_sent
  from public.reminder_log r join public.customer_identities i on i.id = r.customer_id where r.send_date = v_today;
  return jsonb_build_object('date', v_today, 'menu', m - 'ids', 'mode', v_mode, 'default_mode', c->>'mode', 'limit', (c->>'limit')::int,
    'gap_days', (c->>'gapDays')::int, 'items', v_items, 'opened', v_open, 'sent', v_sent, 'held', v_skips);
end $$;

-- one step on one customer. open -> (sent | release); skip; not_on_whatsapp; asked_to_stop; undo
create or replace function cx.reminder_act(p_customer uuid, p_action text, p_sender text, p_by text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_today date := cx.today_ist(); v_root uuid := cx.root_of(p_customer); r public.reminder_log; p record; c jsonb := cx.reminder_cfg(); v_contact bigint;
begin
  if p_sender not in ('phone','claude') then raise exception 'invalid sender'; end if;
  -- one lock for the whole list, so the two senders can never take the same person or pass the limit
  perform pg_advisory_xact_lock(hashtext('cx.reminder_act'));
  select * into r from public.reminder_log where customer_id = v_root
    and (send_date = v_today or (send_date = v_today - 1 and status = 'opened' and p_action in ('sent','release')))
    order by send_date desc limit 1;

  if p_action = 'open' then
    if r.id is not null then
      if r.status = 'opened' and r.sender = p_sender then return jsonb_build_object('ok', true, 'message', r.message); end if;
      return jsonb_build_object('ok', false, 'reason', 'done_today');
    end if;
    -- Claude may only message people the owner approved today; an approval ends at midnight IST
    if p_sender = 'claude' and not exists (select 1 from public.cx_config k where k.key = 'reminders_approved'
         and k.value->>'date' = v_today::text and k.value->'ids' ? v_root::text) then return jsonb_build_object('ok', false, 'reason', 'not_approved'); end if;
    if c->>'today_mode' <> 'both' and c->>'today_mode' <> p_sender then return jsonb_build_object('ok', false, 'reason', 'other_sender'); end if;
    if not (cx.reminder_menu()->>'published')::boolean then return jsonb_build_object('ok', false, 'reason', 'no_menu'); end if;
    if (select count(*) from public.reminder_log where send_date = v_today and status in ('opened','sent')) >= (c->>'limit')::int then
      return jsonb_build_object('ok', false, 'reason', 'limit'); end if;
    select * into p from cx.reminder_pool() q where q.customer_id = v_root;
    if not found then return jsonb_build_object('ok', false, 'reason', 'ordered'); end if;
    if p.skip is not null then return jsonb_build_object('ok', false, 'reason', p.skip); end if;
    insert into public.reminder_log(send_date, customer_id, sender, status, message, dish, basis, days_since, acted_by)
    values (v_today, v_root, p_sender, 'opened', p.message, p.dish, p.basis, p.days_since, p_by);
    return jsonb_build_object('ok', true, 'message', p.message);

  elsif p_action = 'sent' then
    if r.id is null or r.status = 'skipped' or r.sender <> p_sender then return jsonb_build_object('ok', false, 'reason', 'not_opened'); end if;
    if r.status = 'opened' then
      insert into public.contact_log(customer_id, contacted_at, channel, message, staff_name, created_by)
      values (v_root, now(), 'whatsapp', r.message, case p_sender when 'claude' then 'Claude (laptop)' else 'Home phone' end, p_by) returning id into v_contact;
      update public.reminder_log set status = 'sent', acted_at = now(), contact_id = v_contact, acted_by = p_by where id = r.id;
    end if;

  elsif p_action = 'release' then
    delete from public.reminder_log where id = r.id and status = 'opened' and sender = p_sender;

  elsif p_action = 'undo' then
    if r.status = 'sent' and r.sender = p_sender then
      update public.contact_log set removed_at = now(), removed_by = p_by where id = r.contact_id;
      delete from public.reminder_log where id = r.id;
    end if;

  elsif p_action in ('skip','not_on_whatsapp','asked_to_stop') then
    if r.id is not null and r.sender <> p_sender then return jsonb_build_object('ok', false, 'reason', 'done_today'); end if;
    if p_action <> 'skip' then
      insert into public.reminder_optout(customer_id, reason, added_by) values (v_root, p_action, p_by)
      on conflict (customer_id) do update set reason = excluded.reason, added_by = excluded.added_by, added_at = now();
    end if;
    if r.id is null then
      insert into public.reminder_log(send_date, customer_id, sender, status, acted_at, acted_by) values (v_today, v_root, p_sender, 'skipped', now(), p_by);
    elsif r.status = 'opened' then
      update public.reminder_log set status = 'skipped', acted_at = now(), acted_by = p_by where id = r.id;
    end if;
  else raise exception 'invalid action';
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- the owner said yes to these names for Claude, today only. Names no longer on Claude's list are dropped.
create or replace function cx.reminder_approve(p_ids uuid[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_ids jsonb;
begin
  select coalesce(jsonb_agg(x->>'id'), '[]') into v_ids from jsonb_array_elements(cx.reminder_state()->'items') x
  where x->>'sender' = 'claude' and (x->>'id')::uuid = any(p_ids);
  insert into public.cx_config(key, value) values ('reminders_approved', jsonb_build_object('date', cx.today_ist(), 'ids', v_ids, 'at', now()))
  on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('approved', jsonb_array_length(v_ids), 'asked', coalesce(array_length(p_ids, 1), 0));
end $$;

-- last 30 days: messages sent and who ordered within 48 hours (not proof that the message caused it)
create or replace function cx.reminder_results() returns jsonb
language sql stable security definer set search_path = '' as $$
  with s as (
    select r.*, o.total from public.reminder_log r
    left join lateral (select o.total from public.orders o
      where cx.norm_phone(o.phone) in (select i.phone_norm from public.customer_identities i where i.id = any(cx.group_ids(cx.root_of(r.customer_id))))
        and o.created_at between r.acted_at and r.acted_at + interval '48 hours' and o.status <> 'rejected' order by o.created_at limit 1) o on true
    where r.status = 'sent' and r.send_date > cx.today_ist() - 30)
  select coalesce(jsonb_agg(to_jsonb(d) order by d.day desc), '[]') from (
    select send_date as day, count(*) filter (where sender = 'phone') phone, count(*) filter (where sender = 'claude') claude,
      count(total) ordered, coalesce(sum(total), 0) revenue from s group by 1) d
$$;

create or replace function public.staff_reminders_today() returns jsonb language plpgsql security definer set search_path = '' as $$
begin perform cx.require_staff(); return cx.reminder_state(); end $$;

create or replace function public.staff_reminder_act(p_customer uuid, p_action text) returns jsonb language plpgsql security definer set search_path = '' as $$
begin perform cx.require_staff(); return cx.reminder_act(p_customer, p_action, 'phone', cx.staff_email()); end $$;

create or replace function public.staff_reminder_results() returns jsonb language plpgsql security definer set search_path = '' as $$
begin perform cx.require_staff(); return cx.reminder_results(); end $$;

create or replace function public.staff_reminder_mode(p_mode text, p_today_only boolean default false) returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  perform cx.require_staff();
  if p_mode not in ('phone','both','claude') then raise exception 'invalid mode'; end if;
  update public.cx_config set value = case when p_today_only
      then value || jsonb_build_object('override', jsonb_build_object('date', cx.today_ist(), 'mode', p_mode))
      else (value - 'override') || jsonb_build_object('mode', p_mode) end
  where key = 'reminders';
  return cx.reminder_state();
end $$;

revoke all on function cx.reminder_cfg(), cx.reminder_menu(), cx.reminder_message(text,text,text,text,text), cx.reminder_pool(), cx.reminder_state(),
  cx.reminder_act(uuid,text,text,text), cx.reminder_results(), cx.reminder_approve(uuid[]) from public, anon, authenticated;
revoke all on function public.staff_reminders_today(), public.staff_reminder_act(uuid,text), public.staff_reminder_results(), public.staff_reminder_mode(text,boolean) from public, anon;
grant execute on function public.staff_reminders_today(), public.staff_reminder_act(uuid,text), public.staff_reminder_results(), public.staff_reminder_mode(text,boolean) to authenticated;
