-- My Homely login: number first (owner's request, 2026-11-29).
--
-- The login screen asks only for the mobile number, then shows a password
-- box to customers who have set a password and sends an SMS code to everyone
-- else. Supabase gives every phone account a password hash (even OTP-only
-- ones), so "has a password" is recorded explicitly when the customer saves
-- one from the login screen.
--
-- login_method() is callable without signing in. It reveals only whether a
-- number has set a My Homely password (accepted by the owner).

alter table public.customer_accounts add column if not exists password_set_at timestamptz;

-- Signed-in customer just saved a password.
create or replace function public.mark_password_set()
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare v_phone text := cx.require_customer();
begin
  insert into public.customer_accounts (user_id, phone, password_set_at, last_login_at)
  values (auth.uid(), v_phone, now(), now())
  on conflict (user_id) do update set password_set_at = now();
end $$;

-- 'password' if this number has set a password, otherwise 'otp'.
create or replace function public.login_method(p_phone text)
returns text
language sql
stable
security definer
set search_path to ''
as $$
  select case when exists (
    select 1
    from public.customer_accounts a
    join auth.users u on u.id = a.user_id
    where a.phone = right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10)
      and a.password_set_at is not null
      and u.phone_confirmed_at is not null
      and coalesce(u.raw_app_meta_data ->> 'role', '') <> 'staff'
  ) then 'password' else 'otp' end
$$;

revoke all on function public.mark_password_set() from public, anon;
grant execute on function public.mark_password_set() to authenticated;
revoke all on function public.login_method(text) from public;
grant execute on function public.login_method(text) to anon, authenticated;
