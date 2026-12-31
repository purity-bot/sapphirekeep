-- ============================================================================
-- migration 0003 · 3.13 · Stripe payments: badge requests, store orders, owner notifications
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- ============================================================================
-- Stripe payments: badge requests (verified by the owner within 48 hours), store orders, owner notifications
-- ============================================================================
create table if not exists public.badge_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  tier text not null check (tier in ('critic', 'creator', 'vip', 'storage')),
  status text not null default 'started' check (status in ('started', 'claimed', 'paid', 'approved', 'declined')),
  renewal boolean not null default false,
  email text, amount int, currency text, stripe_session text unique, stripe_customer text, note text,
  created_at timestamptz not null default now(), paid_at timestamptz, due_at timestamptz, decided_at timestamptz
);
create index if not exists badge_requests_user on public.badge_requests (user_id, created_at desc);
alter table public.badge_requests drop constraint if exists badge_requests_tier_check;
alter table public.badge_requests add constraint badge_requests_tier_check check (tier in ('critic', 'creator', 'vip', 'storage'));
create table if not exists public.dev_notifications (id bigserial primary key, kind text not null, title text not null, body text, ref text, created_at timestamptz not null default now(), read boolean not null default false);
create table if not exists public.orders (id bigserial primary key, item text, stripe_session text unique, email text, amount int, currency text, created_at timestamptz not null default now());

create or replace function public.dev_notify(k text, t text, b text, r text) returns void language sql security definer set search_path = public as
$$ insert into public.dev_notifications (kind, title, body, ref) values (k, t, b, r) $$;
create or replace function public.tier_name(t text) returns text language sql immutable as $$ select case t when 'vip' then 'VIP Creator' when 'creator' then 'Creator' when 'storage' then 'Storage+' else 'VIP' end $$;

-- a listener starts paying: this id goes to Stripe as client_reference_id
create or replace function public.request_badge(t text) returns uuid language plpgsql security definer set search_path = public as $$
declare rid uuid;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if t = 'creator' then raise exception 'apply_for_creator' using hint = 'The Creator badge is given by the artist. Apply for it instead.'; end if;
  if t not in ('critic', 'vip', 'storage') then raise exception 'bad_badge'; end if;
  if t = 'vip' and not public.has_badge('creator') then raise exception 'needs_creator' using hint = 'VIP Creator is for people who already have the Creator badge.'; end if;
  if not public.can_post() then raise exception 'blocked'; end if;
  select id into rid from public.badge_requests where user_id = auth.uid() and tier = t and status = 'started' and created_at > now() - interval '1 day' order by created_at desc limit 1;
  if rid is null then insert into public.badge_requests (user_id, tier, email) values (auth.uid(), t, (select email from auth.users where id = auth.uid())) returning id into rid; end if;
  return rid;
end $$;

-- back from Stripe (for sites without the webhook): the listener says they've paid; the owner checks Stripe
create or replace function public.claim_badge_paid(rid uuid) returns timestamptz language plpgsql security definer set search_path = public as $$
declare d timestamptz; who text; t text;
begin
  update public.badge_requests set status = 'claimed', paid_at = now(), due_at = now() + interval '48 hours'
    where id = rid and user_id = auth.uid() and status = 'started' returning due_at, tier into d, t;
  if found then
    who := coalesce((select display_name from public.profiles where id = auth.uid()), 'A listener');
    perform public.dev_notify('badge', 'Badge payment to verify', who || ' says they paid for ' || public.tier_name(t) || '. Check Stripe, then verify within 48 hours.', rid::text);
  end if;
  return coalesce(d, (select due_at from public.badge_requests where id = rid and user_id = auth.uid()));
end $$;

-- called only by the Stripe webhook (service role)
create or replace function public.stripe_paid(rid uuid, sess text, cust text, amt int, cur text, mail text) returns void language plpgsql security definer set search_path = public as $$
declare r public.badge_requests; who text;
begin
  update public.badge_requests set status = case when status in ('started', 'claimed') then 'paid' else status end,
    stripe_session = coalesce(stripe_session, sess), stripe_customer = coalesce(cust, stripe_customer), amount = amt, currency = cur, email = coalesce(mail, email),
    paid_at = coalesce(paid_at, now()), due_at = coalesce(due_at, now() + interval '48 hours') where id = rid returning * into r;
  if not found then perform public.dev_notify('order', 'Stripe payment with an unknown badge request', coalesce(mail, 'Someone') || ' paid ' || coalesce(amt, 0) / 100.0 || ' ' || upper(coalesce(cur, '')) || '. Check Stripe.', sess); return; end if;
  who := coalesce((select display_name from public.profiles where id = r.user_id), coalesce(mail, 'A listener'));
  if r.status = 'paid' then perform public.dev_notify('badge', 'Stripe confirmed a badge payment', who || ' paid for ' || public.tier_name(r.tier) || '. Verify by ' || to_char(r.due_at at time zone 'utc', 'Mon DD HH24:MI') || ' UTC.', rid::text); end if;
end $$;
create or replace function public.stripe_renewal(cust text, sess text, amt int, cur text, mail text) returns void language plpgsql security definer set search_path = public as $$
declare last public.badge_requests; rid uuid; who text;
begin
  select * into last from public.badge_requests where stripe_customer = cust and status in ('approved', 'paid') order by created_at desc limit 1;
  if not found then perform public.dev_notify('order', 'Subscription renewal from an unknown customer', coalesce(mail, cust) || ' renewed. Check Stripe.', sess); return; end if;
  insert into public.badge_requests (user_id, tier, status, renewal, email, amount, currency, stripe_session, stripe_customer, paid_at, due_at)
    values (last.user_id, last.tier, 'paid', true, coalesce(mail, last.email), amt, cur, sess, cust, now(), now() + interval '48 hours') on conflict (stripe_session) do nothing returning id into rid;
  if rid is null then return; end if;
  who := coalesce((select display_name from public.profiles where id = last.user_id), 'A listener');
  perform public.dev_notify('badge', 'Badge renewal to verify', who || ' renewed ' || public.tier_name(last.tier) || ' for another month.', rid::text);
end $$;
create or replace function public.stripe_order(item text, sess text, mail text, amt int, cur text) returns void language plpgsql security definer set search_path = public as $$
declare n bigint;
begin
  insert into public.orders (item, stripe_session, email, amount, currency) values (item, sess, mail, amt, cur) on conflict (stripe_session) do nothing returning id into n;
  if n is not null then perform public.dev_notify('order', 'New order', coalesce(mail, 'Someone') || ' paid ' || to_char(coalesce(amt, 0) / 100.0, 'FM999999990.00') || ' ' || upper(coalesce(cur, '')) || ' for ' || coalesce(item, 'an item') || '.', sess); end if;
end $$;

-- the owner verifies (or declines) within 48 hours
create or replace function public.decide_badge(rid uuid, ok boolean, why text) returns void language plpgsql security definer set search_path = public as $$
declare r public.badge_requests; p public.profiles;
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  select * into r from public.badge_requests where id = rid for update; if not found then raise exception 'not found'; end if;
  if ok and r.tier = 'storage' then
    insert into public.profiles (id, display_name) values (r.user_id, 'Listener') on conflict (id) do nothing;
    update public.profiles set storage_plus_until = greatest(coalesce(storage_plus_until, now()), now()) + interval '30 days' where id = r.user_id;
    update public.badge_requests set status = 'approved', decided_at = now(), note = left(why, 300) where id = rid;
    insert into public.user_notifications (user_id, kind, title, body, link) values (r.user_id, 'system', 'Storage+ verified', 'Storage+ is on: +635 GB and Studio + sound. Thank you!', '#/settings');
  elsif ok then
    insert into public.profiles (id, display_name) values (r.user_id, 'Listener') on conflict (id) do nothing;
    select * into p from public.profiles where id = r.user_id;
    update public.profiles set badge = r.tier,
      badge_until = (case when p.badge = r.tier and p.badge_until > now() then p.badge_until else now() end) + interval '30 days' where id = r.user_id;
    update public.badge_requests set status = 'approved', decided_at = now(), note = left(why, 300) where id = rid;
    insert into public.user_notifications (user_id, kind, title, body, link) values (r.user_id, 'system', public.tier_name(r.tier) || ' verified', 'Your badge is on. Thank you for supporting the artist.', '#/settings');
    insert into public.moderation_log (user_id, action, why) values (r.user_id, 'badge', public.tier_name(r.tier) || ' verified');
  else
    update public.badge_requests set status = 'declined', decided_at = now(), note = left(why, 300) where id = rid;
    insert into public.user_notifications (user_id, kind, title, body, link) values (r.user_id, 'system', public.tier_name(r.tier) || ' not verified', left(coalesce(why, ''), 300), null);
  end if;
  update public.dev_notifications set read = true where ref = rid::text;
end $$;

insert into public.sk_migrations (version, name) values ('0003', 'payments') on conflict (version) do nothing;
