-- Credit tab worked out on the server (2026-11-29)
-- The owner dashboard used to download every credit_ledger row (293 KB and
-- growing ~215 KB/month) and was silently cut at 1,000 rows. Now:
--   staff_credit_summary()      one line per customer (balance, last entry, count)
--   staff_credit_reconcile(...)  duplicate / phantom auto-debit clean-up checked
--                                against ALL orders, with a backup of removed rows
-- A customer's entries are read directly (RLS: staff only) when the owner opens them.

create or replace function public.staff_credit_summary(p_phones text[] default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  perform cx.require_staff();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'phone', l.phone,
             'name', coalesce(c.name, ''),
             'tower', coalesce(c.tower, ''),
             'flat', coalesce(c.flat, ''),
             'balance', l.balance,
             'lastDate', l.last_date,
             'entryCount', l.n)
           order by l.phone)
    from (select phone,
                 sum(case when type = 'debit' then amount else -amount end) as balance,
                 max(created_at) as last_date,
                 count(*) as n
            from public.credit_ledger
           where p_phones is null or phone = any(p_phones)
           group by phone) l
    left join public.customers c on c.phone = l.phone
  ), '[]'::jsonb);
end $$;
revoke all on function public.staff_credit_summary(text[]) from public, anon;
grant execute on function public.staff_credit_summary(text[]) to authenticated;

-- Rows removed by reconcile are copied here first (private: no API access).
create table if not exists public.credit_reconcile_backup (
  like public.credit_ledger including defaults,
  removed_at timestamptz not null default now(),
  removed_by text
);
alter table public.credit_reconcile_backup enable row level security;
revoke all on public.credit_reconcile_backup from anon, authenticated;

-- Auto-debits ("Order delivered") that are wrong for sure:
--   * a second (or later) debit for the same order  → duplicate
--     (keeps the "dlv:<order id>" one, else the earliest)
--   * a debit for an order that exists but is not delivered → phantom
-- Debits whose order can't be found are left alone, and nothing is ever added.
create or replace function public.staff_credit_reconcile(p_apply boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ids       text[];
  v_count     int;
  v_amount    numeric;
  v_manual    int;
  v_delivered int;
  v_before    numeric;
  v_after     numeric;
begin
  perform cx.require_staff();

  select coalesce(array_agg(x.id), '{}'), count(*), coalesce(sum(x.amount), 0)
    into v_ids, v_count, v_amount
  from (
    select l.id, l.amount, o.status,
           row_number() over (partition by l.order_id
                              order by (l.id = 'dlv:' || l.order_id) desc, l.created_at, l.id) as rn
      from public.credit_ledger l
      join public.orders o on o.id = l.order_id
     where l.type = 'debit' and l.note = 'Order delivered'
  ) x
  where x.status <> 'delivered' or x.rn > 1;

  select count(*) into v_manual from public.credit_ledger where coalesce(note, '') <> 'Order delivered';
  select count(*) into v_delivered from public.orders where status = 'delivered';

  select coalesce(sum(greatest(b, 0)), 0) into v_before
    from (select sum(case when type = 'debit' then amount else -amount end) b from public.credit_ledger group by phone) t;
  select coalesce(sum(greatest(b, 0)), 0) into v_after
    from (select sum(case when type = 'debit' then amount else -amount end) b
            from public.credit_ledger where not (id = any(v_ids)) group by phone) t;

  if p_apply and v_count > 0 then
    insert into public.credit_reconcile_backup
      select l.*, now(), cx.staff_email() from public.credit_ledger l where l.id = any(v_ids);
    delete from public.credit_ledger where id = any(v_ids);
  end if;

  return jsonb_build_object(
    'duplicatesRemoved', v_count,
    'phantomAmount', v_amount,
    'manualPreserved', v_manual,
    'deliveredCount', v_delivered,
    'currentNetOwed', v_before,
    'newNetOwed', v_after,
    'applied', p_apply and v_count > 0);
end $$;
revoke all on function public.staff_credit_reconcile(boolean) from public, anon;
grant execute on function public.staff_credit_reconcile(boolean) to authenticated;
