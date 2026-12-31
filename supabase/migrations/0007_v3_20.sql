-- ============================================================================
-- migration 0007 · 3.20 · Sapphire Relay and visitors
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- ================= 3.20: Sapphire Relay (private, encrypted sign-up email) =================
-- An alias like quiet-river-4821@relay.your-domain. The visitor's device makes a key pair; only the public key comes here. Mail
-- for the alias arrives at the server function, which reads it once (to find codes and links and check for phishing),
-- encrypts it to the device's public key and stores only the ciphertext. Only that device can read it.
create table if not exists public.relay_config (k text primary key, v text not null);
create table if not exists public.relay_aliases (
  alias text primary key check (alias ~ '^[a-z0-9-]{6,40}@[a-z0-9.-]{3,120}$'),
  pubkey jsonb not null, claim_hash text not null check (claim_hash ~ '^[0-9a-f]{64}$'),
  user_id uuid references auth.users on delete cascade, ip_hash text,
  created_at timestamptz not null default now(), last_mail_at timestamptz, burned_at timestamptz
);
create table if not exists public.relay_messages (id bigserial primary key, alias text not null references public.relay_aliases on delete cascade, ct text not null, iv text not null, epk jsonb not null, size int, received_at timestamptz not null default now());
alter table public.relay_config enable row level security; alter table public.relay_aliases enable row level security; alter table public.relay_messages enable row level security;
create or replace function public.relay_config_set(domain text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  if domain !~ '^[a-z0-9.-]{3,120}$' then raise exception 'bad_domain'; end if;
  insert into public.relay_config (k, v) values ('domain', lower(domain)) on conflict (k) do update set v = excluded.v;
end $$;
create or replace function public.relay_domain() returns text language sql stable security definer set search_path = public as $$ select v from public.relay_config where k = 'domain' $$;
-- who is asking, without storing who they are: a hash of address and browser with a salt that changes every day
create table if not exists public.site_salts (day date primary key, salt text not null);
alter table public.site_salts enable row level security;
create or replace function public.site_visitor_hash() returns text language plpgsql security definer set search_path = public as $$
declare h json := nullif(current_setting('request.headers', true), '')::json; ip text; ua text; sl text;
begin
  if h is null then return null; end if;
  ip := trim(split_part(coalesce(h->>'x-forwarded-for', h->>'x-real-ip', ''), ',', 1)); ua := coalesce(h->>'user-agent', '');
  if ip = '' then return null; end if;
  delete from public.site_salts where day < current_date - 1;
  insert into public.site_salts (day, salt) values (current_date, encode(sha256(convert_to(gen_random_uuid()::text || clock_timestamp()::text, 'UTF8')), 'hex')) on conflict (day) do nothing;
  select salt into sl from public.site_salts where day = current_date;
  return encode(sha256(convert_to(sl || '|' || ip || '|' || ua, 'UTF8')), 'hex');
end $$;
create or replace function public.relay_create(pub jsonb, claim text) returns text language plpgsql security definer set search_path = public as $$
declare dom text := public.relay_domain(); a text; ih text := public.site_visitor_hash(); n int := 0;
  w1 text[] := array['quiet','silver','velvet','amber','lunar','misty','cobalt','golden','hollow','crystal','gentle','wild','paper','neon','frost','ember','sable','cedar','opal','indigo'];
  w2 text[] := array['river','harbor','meadow','echo','comet','willow','tide','canyon','lantern','orbit','prairie','lagoon','summit','ember','delta','sparrow','glacier','reef','grove','dune'];
begin
  if dom is null then raise exception 'relay_off' using hint = 'The site owner hasn’t set up Sapphire Relay yet.'; end if;
  if jsonb_typeof(pub) <> 'object' or pub->>'kty' <> 'EC' or pub->>'crv' <> 'P-256' or coalesce(pub->>'x', '') !~ '^[A-Za-z0-9_-]{43}$' or coalesce(pub->>'y', '') !~ '^[A-Za-z0-9_-]{43}$' or pub ? 'd' then raise exception 'bad_key'; end if;
  if claim !~ '^[0-9a-f]{64}$' then raise exception 'bad_claim'; end if;
  -- housekeeping: aliases never used for an account expire after a day; messages after 7 days
  delete from public.relay_aliases where user_id is null and created_at < now() - interval '24 hours';
  delete from public.relay_messages where received_at < now() - interval '7 days';
  if ih is not null and (select count(*) from public.relay_aliases where ip_hash = ih and created_at > now() - interval '1 hour') >= 5 then raise exception 'relay_rate' using hint = 'Too many new addresses from here. Try again in an hour.'; end if;
  if (select count(*) from public.relay_aliases where created_at > now() - interval '1 hour') >= 500 then raise exception 'relay_rate' using hint = 'Sapphire Relay is busy. Try again soon.'; end if;
  loop
    a := w1[1 + floor(random() * array_length(w1, 1))::int] || '-' || w2[1 + floor(random() * array_length(w2, 1))::int] || '-' || lpad(floor(random() * 10000)::int::text, 4, '0') || '@' || dom;
    exit when not exists (select 1 from public.relay_aliases where alias = a); n := n + 1; if n > 50 then raise exception 'relay_full'; end if;
  end loop;
  insert into public.relay_aliases (alias, pubkey, claim_hash, ip_hash) values (a, pub, claim, ih);
  return a;
end $$;
-- the inbox, as ciphertext: for the device that made the alias (its claim) or the account it belongs to
create or replace function public.relay_inbox(a text, claim text) returns table (id bigint, ct text, iv text, epk jsonb, size int, received_at timestamptz) language plpgsql security definer set search_path = public as $$
declare r record;
begin
  select * into r from public.relay_aliases ra where ra.alias = lower(a); if not found or r.burned_at is not null then raise exception 'no_alias'; end if;
  if encode(sha256(convert_to(coalesce(claim, ''), 'UTF8')), 'hex') <> r.claim_hash and (auth.uid() is null or r.user_id is distinct from auth.uid()) then raise exception 'not_yours'; end if;
  delete from public.relay_messages m where m.alias = r.alias and m.received_at < now() - interval '7 days';
  return query select m.id, m.ct, m.iv, m.epk, m.size, m.received_at from public.relay_messages m where m.alias = r.alias order by m.id desc limit 50;
end $$;
-- after signing up with the alias: it belongs to this account from now on (and stops expiring)
create or replace function public.relay_attach(a text, claim text) returns boolean language plpgsql security definer set search_path = public as $$
declare r record; em text;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  select * into r from public.relay_aliases where alias = lower(a); if not found or r.burned_at is not null then raise exception 'no_alias'; end if;
  if encode(sha256(convert_to(coalesce(claim, ''), 'UTF8')), 'hex') <> r.claim_hash then raise exception 'not_yours'; end if;
  select lower(email) into em from auth.users where id = auth.uid(); if em is distinct from r.alias then raise exception 'not_this_account'; end if;
  update public.relay_aliases set user_id = auth.uid() where alias = r.alias; return true;
end $$;
-- move the inbox to a new device (signed in as the alias's account): a new public key; old mail stays unreadable
create or replace function public.relay_rekey(a text, pub jsonb, claim text) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if pub->>'kty' <> 'EC' or pub->>'crv' <> 'P-256' or pub ? 'd' or claim !~ '^[0-9a-f]{64}$' then raise exception 'bad_key'; end if;
  update public.relay_aliases set pubkey = pub, claim_hash = claim where alias = lower(a) and user_id = auth.uid() and burned_at is null;
  if not found then raise exception 'not_yours'; end if;
  delete from public.relay_messages where alias = lower(a); return true;
end $$;
-- switch an alias off for good (only one not used by an account; an account's alias changes with its email)
create or replace function public.relay_burn(a text, claim text) returns boolean language plpgsql security definer set search_path = public as $$
declare r record;
begin
  select * into r from public.relay_aliases where alias = lower(a); if not found then return false; end if;
  if encode(sha256(convert_to(coalesce(claim, ''), 'UTF8')), 'hex') <> r.claim_hash then raise exception 'not_yours'; end if;
  if r.user_id is not null then raise exception 'in_use' using hint = 'This address signs you in. Change your account email first.'; end if;
  delete from public.relay_messages where alias = r.alias; update public.relay_aliases set burned_at = now() where alias = r.alias; return true;
end $$;
-- for the server function only: the public key to encrypt to, and delivery of the ciphertext
create or replace function public.svc_relay_key(a text) returns jsonb language sql stable security definer set search_path = public as $$
  select pubkey from public.relay_aliases where alias = lower(a) and burned_at is null and (user_id is not null or created_at > now() - interval '24 hours')
$$;
create or replace function public.svc_relay_deliver(a text, ct text, iv text, epk jsonb, size int) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.relay_aliases where alias = lower(a) and burned_at is null) then return false; end if;
  if char_length(ct) > 400000 then raise exception 'too_big'; end if;
  insert into public.relay_messages (alias, ct, iv, epk, size) values (lower(a), ct, iv, epk, size);
  update public.relay_aliases set last_mail_at = now() where alias = lower(a);
  delete from public.relay_messages where alias = lower(a) and id not in (select id from public.relay_messages where alias = lower(a) order by id desc limit 50);
  return true;
end $$;

-- ================= 3.20: visitors (no cookies, no stored addresses) =================
create table if not exists public.site_visits (day date not null, h text not null, primary key (day, h));
create table if not exists public.site_visit_counts (day date primary key, visits int not null default 0);
create table if not exists public.site_presence (sid text primary key, user_id uuid, last_seen timestamptz not null default now());
create table if not exists public.user_active_days (user_id uuid not null references auth.users on delete cascade, day date not null, primary key (user_id, day));
create table if not exists public.site_stats_anchor (id int primary key default 1 check (id = 1), start_day date not null default current_date);
alter table public.site_visits enable row level security; alter table public.site_visit_counts enable row level security; alter table public.site_presence enable row level security;
alter table public.user_active_days enable row level security; alter table public.site_stats_anchor enable row level security;
-- one call per visit. With Global Privacy Control on, the visit is counted but no hash is made
create or replace function public.record_visit(gpc boolean default false) returns void language plpgsql security definer set search_path = public as $$
declare v_h text;
begin
  insert into public.site_stats_anchor (id) values (1) on conflict (id) do nothing;
  if not coalesce(gpc, false) then v_h := public.site_visitor_hash(); end if;
  if v_h is not null then insert into public.site_visits (day, h) values (current_date, v_h) on conflict do nothing; end if;
  insert into public.site_visit_counts (day, visits) values (current_date, 1) on conflict (day) do update set visits = public.site_visit_counts.visits + 1;
  if auth.uid() is not null then insert into public.user_active_days (user_id, day) values (auth.uid(), current_date) on conflict do nothing; end if;
  delete from public.site_visits where day < current_date - 400;
end $$;
-- every minute while the page is open: who is here right now
create or replace function public.site_heartbeat(gpc boolean default false) returns void language plpgsql security definer set search_path = public as $$
declare v_sid text;
begin
  v_sid := case when auth.uid() is not null then 'u:' || auth.uid()::text when not coalesce(gpc, false) then 'v:' || public.site_visitor_hash() end;
  if v_sid is null then return; end if;
  insert into public.site_presence (sid, user_id, last_seen) values (v_sid, auth.uid(), now()) on conflict (sid) do update set last_seen = now(), user_id = excluded.user_id;
  if auth.uid() is not null then insert into public.user_active_days (user_id, day) values (auth.uid(), current_date) on conflict do nothing; end if;
  delete from public.site_presence where last_seen < now() - interval '1 hour';
end $$;
-- the artist's numbers. Active users count by 9-month period: a new period starts every 9 months from the first visit
create or replace function public.site_stats() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare a date; n int; ps date; pe date; periods jsonb := '[]'::jsonb; k int;
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  select start_day into a from public.site_stats_anchor where id = 1; a := coalesce(a, current_date);
  n := floor(((extract(year from age(current_date, a)) * 12) + extract(month from age(current_date, a))) / 9)::int;
  ps := (a + make_interval(months => n * 9))::date; pe := (ps + interval '9 months')::date;
  for k in 0..n loop
    periods := periods || jsonb_build_object('start', (a + make_interval(months => k * 9))::date, 'end', (a + make_interval(months => (k + 1) * 9))::date,
      'active', (select count(distinct user_id) from public.user_active_days where day >= (a + make_interval(months => k * 9))::date and day < (a + make_interval(months => (k + 1) * 9))::date));
  end loop;
  return jsonb_build_object(
    'visitors_today', (select count(*) from public.site_visits where day = current_date),
    'visits_today', coalesce((select visits from public.site_visit_counts where day = current_date), 0),
    'visitors_7d', (select count(*) from public.site_visits where day > current_date - 7),
    'visits_7d', coalesce((select sum(visits) from public.site_visit_counts where day > current_date - 7), 0),
    'visitors_30d', (select count(*) from public.site_visits where day > current_date - 30),
    'visits_30d', coalesce((select sum(visits) from public.site_visit_counts where day > current_date - 30), 0),
    'visits_all', coalesce((select sum(visits) from public.site_visit_counts), 0),
    'online_now', (select count(*) from public.site_presence where last_seen > now() - interval '5 minutes'),
    'online_signed_in', (select count(*) from public.site_presence where last_seen > now() - interval '5 minutes' and user_id is not null),
    'active_period', (select count(distinct user_id) from public.user_active_days where day >= ps and day < pe),
    'period_start', ps, 'period_end', pe, 'periods', periods,
    'daily', (select coalesce(jsonb_agg(jsonb_build_object('day', d::date, 'visitors', (select count(*) from public.site_visits v where v.day = d::date), 'visits', coalesce((select visits from public.site_visit_counts c where c.day = d::date), 0)) order by d), '[]'::jsonb)
              from generate_series(current_date - 29, current_date, interval '1 day') d));
end $$;

insert into public.sk_migrations (version, name) values ('0007', 'v3_20') on conflict (version) do nothing;
