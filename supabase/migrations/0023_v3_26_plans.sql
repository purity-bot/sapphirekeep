-- migration 0023 · 3.26 · plans for everyone: Renaissance tiers, Supporter and Beta badges, yearly plans, Storage+ in two sizes, feedback, my data, release alerts, party replays, streaming copies, learning from uploads
-- 3.26: plans for everyone (who gets what), Renaissance tiers, Supporter and Beta badges, yearly plans,
-- Storage+ in two sizes, feedback, download my data, release alerts, party chat replays, remix judge notes,
-- a "what I make" line and links for members, a preferred language, streaming copies and learning from uploads (opt-in).
-- Safe to run more than once.

-- ---------- profiles: new fields ----------
alter table public.profiles add column if not exists storage_plus_gb int check (storage_plus_gb is null or storage_plus_gb in (100, 250, 635));
alter table public.profiles add column if not exists ren_tier text not null default 'free' check (ren_tier in ('free', 'paid', 'plus'));
alter table public.profiles add column if not exists ren_max_until timestamptz;
alter table public.profiles add column if not exists supporter_at timestamptz;
alter table public.profiles add column if not exists beta_at timestamptz;
alter table public.profiles add column if not exists makes text check (makes is null or char_length(makes) <= 80);
alter table public.profiles add column if not exists links jsonb not null default '[]'::jsonb;
alter table public.profiles add column if not exists lang text check (lang is null or lang ~ '^[a-z]{2}(-[A-Za-z]{2,4})?$');
alter table public.profiles drop constraint if exists profiles_links_shape;
alter table public.profiles add constraint profiles_links_shape check (jsonb_typeof(links) = 'array' and jsonb_array_length(links) <= 8 and octet_length(links::text) <= 4000);

-- links a member shows on their profile: up to 8 https addresses with a short label
create or replace function public.links_ok(l jsonb) returns boolean language sql immutable set search_path = '' as $$
  select jsonb_typeof(l) = 'array' and jsonb_array_length(l) <= 8 and not exists (
    select 1 from jsonb_array_elements(l) e
    where jsonb_typeof(e) <> 'object' or coalesce(e ->> 'url', '') !~ '^https://[^[:space:]<>"''`]{4,}$' or char_length(e ->> 'url') > 300
       or char_length(coalesce(e ->> 'label', '')) > 40)
$$;

-- the "what I make" line passes the same check as comments (run with the server's rights, as the guard runs as the member)
create or replace function public.makes_ok(t text) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select flag from public.mod_analyze(t, false, null, 0)) = 'green', false)
$$;
grant execute on function public.makes_ok(text) to anon, authenticated;

-- the profile guard from 0022, plus: plan fields are the server's to set; links must be https; the "what I make" line is checked like comments
create or replace function public.profiles_guard() returns trigger language plpgsql set search_path = public as $$
begin
  if current_user in ('authenticated', 'anon') and not public.is_owner() then
    if tg_op = 'INSERT' then new.iq := 1; new.badge := 'none'; new.badge_until := null; new.vinyl := null; new.theme_url := null; new.creator := false; new.storage_plus_until := null;
      new.learn_share := false; new.learn_share_at := null; new.learn_share_ver := null;
      new.storage_plus_gb := null; new.ren_tier := 'free'; new.ren_max_until := null; new.supporter_at := null; new.beta_at := null;
    else
      new.iq := old.iq; new.badge := old.badge; new.badge_until := old.badge_until; new.creator := old.creator; new.storage_plus_until := old.storage_plus_until;
      new := jsonb_populate_record(new, jsonb_build_object('resale_flags', to_jsonb(old) -> 'resale_flags'));   -- resale flags are the server's to set
      new.learn_share := old.learn_share; new.learn_share_at := old.learn_share_at; new.learn_share_ver := old.learn_share_ver;   -- 3.25.3: consent only via learn_share_set
      new.storage_plus_gb := old.storage_plus_gb; new.ren_tier := old.ren_tier; new.ren_max_until := old.ren_max_until;            -- 3.26: plans only via verified payments
      new.supporter_at := old.supporter_at; new.beta_at := old.beta_at;                                                           -- 3.26: badges only via the server
      if old.iq < public.master_at() then new.vinyl := old.vinyl; end if;
      if old.iq < public.master_at() and not (old.badge = 'vip' and coalesce(old.badge_until > now(), true)) then new.theme_url := old.theme_url; end if;
    end if;
  end if;
  if new.badge not in ('none', 'critic', 'creator', 'vip') then raise exception 'bad_badge'; end if;
  if new.vinyl is not null and new.vinyl not in ('liquid-black', 'liquid-white', 'smoke', 'royal-ore', 'platinum', 'diamond', 'onyx', 'bw-metal', 'inverted-heaven', 'aurora', 'molten-gold', 'midnight-sapphire', 'rose-quartz', 'obsidian-flame') then raise exception 'bad_vinyl'; end if;
  if new.theme_url is not null and (new.theme_url !~* '^https://[^\s"<>#]+\.(wav|mp3)(\?[^\s"<>#]*)?(#[a-z0-9=&.%_-]*)?$' or char_length(new.theme_url) > 1200) then raise exception 'theme_must_be_wav' using hint = 'Use a WAV or MP3 file.'; end if;
  if not public.links_ok(coalesce(new.links, '[]'::jsonb)) then raise exception 'bad_links' using hint = 'Up to 8 links, each an https address with a short label.'; end if;
  if new.makes is not null then
    new.makes := nullif(btrim(new.makes), '');
    if new.makes is not null and (tg_op = 'INSERT' or new.makes is distinct from old.makes) and not public.makes_ok(new.makes) then raise exception 'makes_not_allowed'; end if;
  end if;
  return new;
end $$;

-- ---------- paid plans: monthly, yearly or once ----------
alter table public.badge_requests add column if not exists period text not null default 'month';
alter table public.badge_requests drop constraint if exists badge_requests_period_check;
alter table public.badge_requests add constraint badge_requests_period_check check (period in ('month', 'year', 'once'));
alter table public.badge_requests drop constraint if exists badge_requests_tier_check;
alter table public.badge_requests add constraint badge_requests_tier_check check (tier in ('critic', 'creator', 'vip', 'storage', 'storage100', 'storage250', 'ren_paid', 'ren_plus', 'ren_max', 'tip'));

create or replace function public.tier_name(t text) returns text language sql immutable set search_path = '' as $$
  select case t when 'vip' then 'VIP Creator' when 'creator' then 'Creator' when 'storage' then 'Storage+' when 'storage100' then 'Storage+ 100 GB'
    when 'storage250' then 'Storage+ 250 GB' when 'ren_paid' then 'Renaissance Paid' when 'ren_plus' then 'Renaissance Paid+' when 'ren_max' then 'Renaissance Maximum'
    when 'tip' then 'Supporter' else 'VIP' end
$$;

-- which periods each plan is sold in
create or replace function public.plan_period_ok(t text, per text) returns boolean language sql immutable set search_path = '' as $$
  select case when t in ('critic', 'vip') then per in ('month', 'year')
    when t in ('storage100', 'storage250') then per = 'month'
    when t in ('ren_paid', 'ren_plus', 'tip') then per = 'once'
    when t = 'ren_max' then per = 'year' else false end
$$;

create or replace function public.request_plan(t text, per text) returns uuid language plpgsql security definer set search_path = public as $$
declare rid uuid;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if t = 'creator' then raise exception 'apply_for_creator' using hint = 'The Creator badge is given by the artist. Apply for it instead.'; end if;
  if t = 'storage' then t := 'storage250'; end if;   -- 3.26: the old single size is now 250 GB
  per := coalesce(per, case when t in ('ren_paid', 'ren_plus', 'tip') then 'once' when t = 'ren_max' then 'year' else 'month' end);
  if not public.plan_period_ok(t, per) then raise exception 'bad_badge'; end if;
  if t = 'vip' and not public.has_badge('creator') then raise exception 'needs_creator' using hint = 'VIP Creator is for people who already have the Creator badge.'; end if;
  if t <> 'tip' and not public.can_post() then raise exception 'blocked'; end if;
  if t = 'ren_paid' and public.ren_tier_of(auth.uid()) in ('paid', 'plus', 'max') then raise exception 'already_have'; end if;
  if t = 'ren_plus' and public.ren_tier_of(auth.uid()) in ('plus', 'max') then raise exception 'already_have'; end if;
  select id into rid from public.badge_requests where user_id = auth.uid() and tier = t and period = per and status = 'started' and created_at > now() - interval '1 day' order by created_at desc limit 1;
  if rid is null then insert into public.badge_requests (user_id, tier, period, email) values (auth.uid(), t, per, (select email from auth.users where id = auth.uid())) returning id into rid; end if;
  return rid;
end $$;

-- the 3.19 call keeps working: monthly badges and Storage+
create or replace function public.request_badge(t text) returns uuid language sql security definer set search_path = public as $$ select public.request_plan(t, null) $$;

create or replace function public.decide_badge(rid uuid, ok boolean, why text) returns void language plpgsql security definer set search_path = public as $$
declare r public.badge_requests; p public.profiles; days int; gb int; msg text;
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  select * into r from public.badge_requests where id = rid for update; if not found then raise exception 'not found'; end if;
  if ok then
    insert into public.profiles (id, display_name) values (r.user_id, 'Listener') on conflict (id) do nothing;
    select * into p from public.profiles where id = r.user_id;
    days := case r.period when 'year' then 365 else 30 end;
    if r.tier in ('storage', 'storage100', 'storage250') then
      gb := case r.tier when 'storage100' then 100 else 250 end;
      update public.profiles set storage_plus_until = greatest(coalesce(storage_plus_until, now()), now()) + make_interval(days => days), storage_plus_gb = gb where id = r.user_id;
      msg := 'Storage+ is on: +' || gb || ' GB of cloud space. Thank you!';
    elsif r.tier = 'ren_paid' then
      update public.profiles set ren_tier = case when ren_tier = 'plus' then 'plus' else 'paid' end where id = r.user_id;
      msg := 'Renaissance Paid is yours to keep: analog plug-ins, premium kits, the learning guide, vocal presets and Faith.';
    elsif r.tier = 'ren_plus' then
      update public.profiles set ren_tier = 'plus' where id = r.user_id;
      msg := 'Renaissance Paid+ is yours to keep: Faith''s pro vocal, drum and melody modes, experimental features and more cloud space.';
    elsif r.tier = 'ren_max' then
      update public.profiles set ren_max_until = greatest(coalesce(ren_max_until, now()), now()) + interval '365 days' where id = r.user_id;
      msg := 'Renaissance Maximum is on for a year: multi-mode sessions, every new plug-in and kit, early access and priority help.';
    elsif r.tier = 'tip' then
      update public.profiles set supporter_at = coalesce(supporter_at, now()) where id = r.user_id;
      msg := 'Thank you for supporting sapphirekeep. Your Supporter badge is yours for good.';
    else
      update public.profiles set badge = r.tier,
        badge_until = (case when p.badge = r.tier and p.badge_until > now() then p.badge_until else now() end) + make_interval(days => days) where id = r.user_id;
      msg := 'Your badge is on' || case when r.period = 'year' then ' for a year' else '' end || '. Thank you for supporting the artist.';
    end if;
    update public.badge_requests set status = 'approved', decided_at = now(), note = left(why, 300) where id = rid;
    insert into public.user_notifications (user_id, kind, title, body, link) values (r.user_id, 'system', public.tier_name(r.tier) || ' verified', msg, case when r.tier like 'ren_%' then '#/renaissance' else '#/settings' end);
    insert into public.moderation_log (user_id, action, why) values (r.user_id, 'badge', public.tier_name(r.tier) || ' verified');
  else
    update public.badge_requests set status = 'declined', decided_at = now(), note = left(why, 300) where id = rid;
    insert into public.user_notifications (user_id, kind, title, body, link) values (r.user_id, 'system', public.tier_name(r.tier) || ' not verified', left(coalesce(why, ''), 300), null);
  end if;
  update public.dev_notifications set read = true where ref = rid::text;
end $$;

-- renewals continue the same plan and period (one-time purchases never renew)
create or replace function public.stripe_renewal(cust text, sess text, amt int, cur text, mail text) returns void language plpgsql security definer set search_path = public as $$
declare last public.badge_requests; rid uuid; who text;
begin
  select * into last from public.badge_requests where stripe_customer = cust and status in ('approved', 'paid') and period <> 'once' order by created_at desc limit 1;
  if not found then perform public.dev_notify('order', 'Subscription renewal from an unknown customer', coalesce(mail, cust) || ' renewed. Check Stripe.', sess); return; end if;
  insert into public.badge_requests (user_id, tier, period, status, renewal, email, amount, currency, stripe_session, stripe_customer, paid_at, due_at)
    values (last.user_id, last.tier, last.period, 'paid', true, coalesce(mail, last.email), amt, cur, sess, cust, now(), now() + interval '48 hours') on conflict (stripe_session) do nothing returning id into rid;
  if rid is null then return; end if;
  who := coalesce((select display_name from public.profiles where id = last.user_id), 'A listener');
  perform public.dev_notify('badge', 'Badge renewal to verify', who || ' renewed ' || public.tier_name(last.tier) || ' for another ' || case when last.period = 'year' then 'year' else 'month' end || '.', rid::text);
end $$;

-- ---------- storage, by plan ----------
-- members' own files (cloud_base): Free 100 MB, VIP 200 MB, Creator 500 MB, VIP Creator 2 GB, Master adds 250 MB; Storage+ adds 100 or 250 GB;
-- Renaissance Paid adds 5 GB and Paid+ or Maximum 25 GB; the owner keeps 635 GB
-- (storage_boost keeps its 3.19 multipliers: it also sizes Creator pages; cloud space has its own table below)
create or replace function public.cloud_base(uid uuid) returns bigint language sql stable security definer set search_path = public as $$
  select ((case public.eff_badge(uid) when 'vip' then 2000 when 'creator' then 500 when 'critic' then 200 else 100 end)
    + case when coalesce((select iq from public.profiles where id = uid), 1) >= public.master_at() then 250 else 0 end)::bigint * 1000000
$$;
revoke execute on function public.cloud_base(uuid) from public, anon, authenticated;

create or replace function public.ren_tier_of(uid uuid) returns text language sql stable security definer set search_path = public as $$
  select case when uid is null then 'free' when public.is_owner_id(uid) then 'max'
    else coalesce((select case when p.ren_max_until > now() then 'max' else p.ren_tier end from public.profiles p where p.id = uid), 'free') end
$$;

create or replace function public.cloud_quota(uid uuid) returns bigint language sql stable security definer set search_path = public as $$
  select public.cloud_base(uid)
    + case when public.is_owner_id(uid) then 635000000000
        when coalesce((select storage_plus_until from public.profiles where id = uid), '-infinity') > now() then coalesce((select storage_plus_gb from public.profiles where id = uid), 250)::bigint * 1000000000
        else 0 end
    + case public.ren_tier_of(uid) when 'paid' then 5000000000 when 'plus' then 25000000000 when 'max' then case when public.is_owner_id(uid) then 0 else 25000000000 end else 0 end
$$;

-- Renaissance cloud projects: Free members keep projects on their device; VIP 10, Creator 25, VIP Creator 100,
-- Renaissance Paid 50, Paid+ and Maximum 200, Storage+ 200, the owner 1,000
create or replace function public.ren_project_limit(uid uuid) returns int language sql stable security definer set search_path = public as $$
  select case when public.is_owner_id(uid) then 1000 else greatest(
    case public.eff_badge(uid) when 'vip' then 100 when 'creator' then 25 when 'critic' then 10 else 0 end,
    case public.ren_tier_of(uid) when 'paid' then 50 when 'plus' then 200 when 'max' then 200 else 0 end,
    case when coalesce((select storage_plus_until from public.profiles where id = uid), '-infinity') > now() then 200 else 0 end,
    case when public.alpha_active(uid) then 25 else 0 end) end
$$;

create or replace function public.ren_cloud_ok(add_bytes bigint) returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and public.ren_project_limit(auth.uid()) > 0
     and coalesce((select sum(bytes) from public.ren_items where user_id = auth.uid()), 0) + add_bytes
         <= least(256000000000, public.cloud_quota(auth.uid()))
$$;

-- what a member's Renaissance tier unlocks (the page asks; the server answers the same for everyone)
create or replace function public.ren_has(uid uuid, f text) returns boolean language sql stable security definer set search_path = public as $$
  select case f
    when 'basic' then true
    when 'analog' then public.ren_tier_of(uid) in ('paid', 'plus', 'max')
    when 'premium_kits' then public.ren_tier_of(uid) in ('paid', 'plus', 'max')
    when 'guide' then public.ren_tier_of(uid) in ('paid', 'plus', 'max')
    when 'vocal_presets' then public.ren_tier_of(uid) in ('paid', 'plus', 'max')
    when 'faith' then public.ren_tier_of(uid) in ('paid', 'plus', 'max')
    when 'faith_pro' then public.ren_tier_of(uid) in ('plus', 'max')
    when 'experimental' then public.ren_tier_of(uid) in ('plus', 'max')
    when 'multi' then public.ren_tier_of(uid) = 'max'
    when 'future' then public.ren_tier_of(uid) = 'max'
    when 'priority' then public.ren_tier_of(uid) = 'max'
    else false end
$$;

create or replace function public.my_plan() returns jsonb language sql stable security definer set search_path = public as $$
  select case when auth.uid() is null then jsonb_build_object('signed_in', false, 'ren', 'free') else jsonb_build_object(
    'signed_in', true, 'badge', public.eff_badge(auth.uid()), 'ren', public.ren_tier_of(auth.uid()),
    'ren_max_until', (select ren_max_until from public.profiles where id = auth.uid()),
    'storage_gb', case when coalesce((select storage_plus_until from public.profiles where id = auth.uid()), '-infinity') > now() then coalesce((select storage_plus_gb from public.profiles where id = auth.uid()), 250) else 0 end,
    'quota', public.cloud_quota(auth.uid()), 'ren_projects', public.ren_project_limit(auth.uid()),
    'supporter', (select supporter_at is not null from public.profiles where id = auth.uid()),
    'beta', (select beta_at is not null from public.profiles where id = auth.uid()),
    'owner', public.is_owner_id(auth.uid())) end
$$;

-- ---------- the public beta and its badge ----------
create table if not exists public.beta_window (
  id int primary key default 1 check (id = 1), open boolean not null default false, opened_at timestamptz, closes_at timestamptz, updated_at timestamptz not null default now()
);
insert into public.beta_window (id) values (1) on conflict (id) do nothing;
alter table public.beta_window enable row level security;
drop policy if exists "anyone reads the beta window" on public.beta_window; create policy "anyone reads the beta window" on public.beta_window for select using (true);
create or replace function public.beta_is_open() returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select open and (closes_at is null or closes_at > now()) from public.beta_window where id = 1), false)
$$;
create or replace function public.beta_set(is_open boolean, closes timestamptz) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  if closes is not null and closes <= now() and is_open then raise exception 'bad_date'; end if;
  update public.beta_window set open = is_open, opened_at = case when is_open and not open then now() else opened_at end, closes_at = closes, updated_at = now() where id = 1;
end $$;
-- members who sign in while the beta is open get the founding badge, once, for good
create or replace function public.beta_join() returns boolean language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.beta_is_open() then return false; end if;
  insert into public.profiles (id, display_name) values (auth.uid(), 'Listener') on conflict (id) do nothing;
  update public.profiles set beta_at = now() where id = auth.uid() and beta_at is null;
  return true;
end $$;
create or replace function public.profile_beta_stamp() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.beta_is_open() then new.beta_at := coalesce(new.beta_at, now()); end if;
  return new;
end $$;
drop trigger if exists profiles_zz_beta on public.profiles;
create trigger profiles_zz_beta before insert on public.profiles for each row execute function public.profile_beta_stamp();

-- ---------- feedback from testers ----------
create table if not exists public.feedback (
  id bigserial primary key, user_id uuid not null default auth.uid() references auth.users on delete cascade,
  kind text not null check (kind in ('bug', 'idea', 'praise', 'other')),
  body text not null check (char_length(btrim(body)) between 3 and 2000),
  page text not null default '' check (char_length(page) <= 200), build text not null default '' check (char_length(build) <= 80),
  device text not null default '' check (char_length(device) <= 200),
  shot_path text check (shot_path is null or shot_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9_-]{6,40}\.(png|jpg|jpeg|webp)$'),
  status text not null default 'new' check (status in ('new', 'seen', 'done')), created_at timestamptz not null default now()
);
create index if not exists feedback_new on public.feedback (status, created_at desc);
create index if not exists feedback_user on public.feedback (user_id, created_at desc);
alter table public.feedback enable row level security;
drop policy if exists "people see their own feedback" on public.feedback; create policy "people see their own feedback" on public.feedback for select using (user_id = (select auth.uid()) or (select public.is_owner()));
create or replace function public.feedback_send(k text, b text, pg text, bld text, dev text, shot text) returns bigint language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); n bigint;
begin
  if me is null then raise exception 'signin'; end if;
  if (select count(*) from public.feedback where user_id = me and created_at > now() - interval '1 day') >= 20 then raise exception 'rate_limit' using hint = 'Up to 20 notes a day.'; end if;
  if shot is not null and split_part(shot, '/', 1) <> me::text then raise exception 'bad_file'; end if;
  insert into public.feedback (user_id, kind, body, page, build, device, shot_path) values (me, k, btrim(b), left(coalesce(pg, ''), 200), left(coalesce(bld, ''), 80), left(coalesce(dev, ''), 200), shot) returning id into n;
  perform public.dev_notify('feedback', 'New ' || k || ' from a tester', coalesce((select display_name from public.profiles where id = me), 'A member') || ': ' || left(btrim(b), 140), n::text);
  return n;
end $$;
create or replace function public.feedback_mark(fid bigint, st text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  if st not in ('new', 'seen', 'done') then raise exception 'bad_status'; end if;
  update public.feedback set status = st where id = fid;
end $$;

-- ---------- download my data ----------
create or replace function public.my_data() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'signin'; end if;
  return jsonb_build_object(
    'exported_at', now(), 'account', (select jsonb_build_object('id', u.id, 'email', u.email, 'created_at', to_jsonb(u) -> 'created_at') from auth.users u where u.id = me),
    'profile', (select to_jsonb(p) - 'resale_flags' from public.profiles p where p.id = me),
    'plan', public.my_plan(),
    'comments', coalesce((select jsonb_agg(jsonb_build_object('track', track_key, 'body', body, 'at', created_at, 'pos', pos) order by created_at) from public.comments where user_id = me), '[]'),
    'ratings', coalesce((select jsonb_agg(to_jsonb(r) - 'user_id') from public.ratings r where r.user_id = me), '[]'),
    'follows', coalesce((select jsonb_agg(jsonb_build_object('follows', followee, 'since', created_at)) from public.follows where follower = me), '[]'),
    'followers', (select count(*) from public.follows where followee = me),
    'projects_stories_merch', coalesce((select jsonb_agg(to_jsonb(i) - 'reports' order by created_at) from public.member_items i where i.user_id = me), '[]'),
    'tracks', coalesce((select jsonb_agg(to_jsonb(t) order by created_at) from public.member_tracks t where t.user_id = me), '[]'),
    'renaissance_projects', coalesce((select jsonb_agg(jsonb_build_object('id', lid, 'title', title, 'updated', updated_at, 'data', data)) from public.ren_projects where user_id = me), '[]'),
    'renaissance_files', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'kind', kind, 'bytes', bytes, 'path', path, 'at', created_at)) from public.ren_items where user_id = me), '[]'),
    'notifications', coalesce((select jsonb_agg(jsonb_build_object('title', title, 'body', body, 'at', created_at, 'read', read) order by created_at desc) from (select * from public.user_notifications where user_id = me order by created_at desc limit 500) n), '[]'),
    'payments', coalesce((select jsonb_agg(jsonb_build_object('plan', public.tier_name(tier), 'period', period, 'status', status, 'amount', amount, 'currency', currency, 'at', created_at) order by created_at) from public.badge_requests where user_id = me), '[]'),
    'feedback', coalesce((select jsonb_agg(jsonb_build_object('kind', kind, 'body', body, 'at', created_at, 'status', status)) from public.feedback where user_id = me), '[]'),
    'learning', (select jsonb_build_object('sharing', learn_share, 'since', learn_share_at) from public.profiles where id = me));
end $$;

-- ---------- release alerts: followers hear about new projects, stories, merch and parties ----------
create or replace function public.alert_followers(host uuid, k text, ttl text, msg text, lnk text) returns void language plpgsql security definer set search_path = public as $$
begin
  if host is null then return; end if;
  insert into public.user_notifications (user_id, from_user, kind, title, body, link)
  select f.follower, host, k, left(ttl, 120), left(msg, 300), lnk from public.follows f
  where f.followee = host and f.follower <> host
    and not exists (select 1 from public.user_status s where s.user_id = f.follower and s.banned)
  limit 5000;
end $$;
revoke execute on function public.alert_followers(uuid, text, text, text, text) from public, anon, authenticated;
create or replace function public.member_items_alert() returns trigger language plpgsql security definer set search_path = public as $$
declare who text := coalesce((select display_name from public.profiles where id = new.user_id), 'Someone you follow');
begin
  if not new.hidden then
    perform public.alert_followers(new.user_id, 'release', who || ' ' || case new.kind when 'project' then 'released a project' when 'story' then 'posted a story' else 'added merch' end,
      new.title, '#/work/' || new.id::text);
  end if;
  return new;
end $$;
drop trigger if exists member_items_zz_alert on public.member_items;
create trigger member_items_zz_alert after insert on public.member_items for each row execute function public.member_items_alert();
create or replace function public.parties_alert() returns trigger language plpgsql security definer set search_path = public as $$
declare who text := coalesce((select display_name from public.profiles where id = new.host), 'Someone you follow');
begin
  if tg_op = 'INSERT' and new.status = 'scheduled' and not new.mvp then   -- an MVP party already tells followers and friends (host_party)
    perform public.alert_followers(new.host, 'party', who || ' scheduled a listening party', new.title || ' · ' || to_char(new.starts_at at time zone 'utc', 'Mon DD, HH24:MI') || ' UTC', '#/party/' || new.id::text);
  elsif tg_op = 'UPDATE' and new.status = 'live' and old.status <> 'live' then
    perform public.alert_followers(new.host, 'party', who || ' is live now', new.title, '#/party/' || new.id::text);
  end if;
  return new;
end $$;
drop trigger if exists parties_zz_alert on public.parties;
create trigger parties_zz_alert after insert or update of status on public.parties for each row execute function public.parties_alert();

-- ---------- party replays: chat (comments on the party) and a reactions timeline, for 7 days after the party ----------
create table if not exists public.party_replays (
  party_id uuid primary key references public.parties on delete cascade, timeline jsonb not null default '[]'::jsonb check (jsonb_typeof(timeline) = 'array' and octet_length(timeline::text) <= 200000),
  saved_at timestamptz not null default now()
);
alter table public.party_replays enable row level security;
drop policy if exists "replays for 7 days" on public.party_replays;
create policy "replays for 7 days" on public.party_replays for select using (exists (select 1 from public.parties p where p.id = party_id and p.status = 'ended' and p.ended_at > now() - interval '7 days'));
create or replace function public.party_replay_save(pid uuid, tl jsonb) returns void language plpgsql security definer set search_path = public as $$
declare p public.parties;
begin
  select * into p from public.parties where id = pid; if not found then raise exception 'not_found'; end if;
  if p.host <> auth.uid() and not public.is_owner() then raise exception 'not_host'; end if;
  if jsonb_typeof(tl) <> 'array' or jsonb_array_length(tl) > 2000 or octet_length(tl::text) > 200000 then raise exception 'too_big'; end if;
  if exists (select 1 from jsonb_array_elements(tl) e where jsonb_typeof(e) <> 'object' or jsonb_typeof(e -> 't') <> 'number' or (e ->> 't')::numeric not between 0 and 86400
      or coalesce(e ->> 'e', '') !~ '^[a-z_]{1,16}$' or (e ? 'n' and (jsonb_typeof(e -> 'n') <> 'number' or (e ->> 'n')::numeric not between 0 and 100000))) then raise exception 'bad_timeline'; end if;
  insert into public.party_replays (party_id, timeline) values (pid, tl) on conflict (party_id) do update set timeline = excluded.timeline, saved_at = now();
  delete from public.party_replays r using public.parties q where q.id = r.party_id and q.ended_at < now() - interval '7 days';   -- tidy older replays
end $$;

-- ---------- remixes: a short note from the judge on the winner ----------
alter table public.remix_contests add column if not exists judge_note text check (judge_note is null or char_length(judge_note) <= 600);
create or replace function public.remix_note(cid uuid, note text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  update public.remix_contests set judge_note = nullif(btrim(left(coalesce(note, ''), 600)), '') where id = cid;
  if not found then raise exception 'not_found'; end if;
end $$;

-- ---------- streaming copies: a small MP3 beside each uploaded song, for playback ----------
alter table public.member_tracks add column if not exists stream_path text check (stream_path is null or stream_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9_-]{6,40}\.mp3$');
alter table public.member_tracks add column if not exists stream_bytes bigint check (stream_bytes is null or stream_bytes between 1 and 52428800);
create or replace function public.member_track_stream(tid uuid, p text, b bigint) returns void language plpgsql security definer set search_path = public as $$
declare t public.member_tracks;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  select * into t from public.member_tracks where id = tid for update; if not found then raise exception 'not_found'; end if;
  if t.user_id <> auth.uid() and not public.is_owner() then raise exception 'not_yours'; end if;
  if p is null or p !~ '\.mp3$' or not public.member_file_ok(t.user_id, p) then raise exception 'bad_file'; end if;
  update public.member_tracks set stream_path = p, stream_bytes = b where id = tid;
end $$;

-- the item as the page sees it, now with each song's streaming copy
create or replace function public.member_item_json(it public.member_items) returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(it) - 'rights_ok' || jsonb_build_object(
    'by', jsonb_build_object('id', p.id, 'name', coalesce(p.display_name, 'Member'), 'handle', p.handle, 'badge', public.eff_badge(it.user_id), 'iq', coalesce(p.iq, 0), 'owner', public.is_owner_id(it.user_id)),
    'tracks', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'pos', t.pos, 'title', t.title, 'lyrics', t.lyrics, 'audio_path', t.audio_path, 'stream_path', t.stream_path, 'dur', t.dur) order by t.pos) from public.member_tracks t where t.item_id = it.id), '[]'::jsonb),
    'mine', it.user_id = auth.uid())
  from (select 1) one left join public.profiles p on p.id = it.user_id
$$;
-- removing an item gives back every file to delete, streaming copies included
create or replace function public.member_item_remove(iid uuid) returns text[] language plpgsql security definer set search_path = public as $$
declare it public.member_items; files text[];
begin
  select * into it from public.member_items where id = iid; if not found then raise exception 'not_found'; end if;
  if it.user_id <> auth.uid() and not public.is_owner() then raise exception 'not_yours'; end if;
  select coalesce(array_agg(audio_path), '{}') || coalesce(array_agg(stream_path) filter (where stream_path is not null), '{}') into files from public.member_tracks where item_id = iid;
  if it.cover_path is not null then files := files || it.cover_path; end if;
  delete from public.member_items where id = iid;
  return files;
end $$;
-- removing one song gives back both its files
create or replace function public.member_track_remove_all(tid uuid) returns text[] language plpgsql security definer set search_path = public as $$
declare r public.member_tracks;
begin
  select * into r from public.member_tracks where id = tid; if not found then raise exception 'not_found'; end if;
  if r.user_id <> auth.uid() and not public.is_owner() then raise exception 'not_yours'; end if;
  delete from public.member_tracks where id = tid;
  update public.member_tracks set pos = pos - 1 where item_id = r.item_id and pos > r.pos;
  return array_remove(array[r.audio_path, r.stream_path], null);
end $$;
grant execute on function public.member_track_remove_all(uuid) to authenticated;

-- ---------- Sapphire learns from uploads (only members who share): numbers about the sound, never the audio ----------
create table if not exists public.upload_features (
  user_id uuid not null references auth.users on delete cascade, item_key text not null check (char_length(item_key) between 3 and 120),
  genre text check (genre is null or char_length(genre) <= 40), feats jsonb not null check (jsonb_typeof(feats) = 'object' and octet_length(feats::text) <= 2000),
  created_at timestamptz not null default now(), primary key (user_id, item_key)
);
alter table public.upload_features enable row level security;
drop policy if exists "own upload features" on public.upload_features; create policy "own upload features" on public.upload_features for select using (user_id = (select auth.uid()));
create or replace function public.learn_upload_save(k text, g text, f jsonb) returns boolean language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); clean jsonb := '{}'::jsonb; key text; lo numeric; hi numeric;
begin
  if me is null then raise exception 'signin'; end if;
  if not coalesce((select learn_share from public.profiles where id = me), false) then return false; end if;   -- consent first
  if jsonb_typeof(f) <> 'object' then raise exception 'bad_features'; end if;
  for key, lo, hi in select * from (values ('lufs', -60, 0), ('peak', -60, 6), ('crest', 0, 40), ('centroid', 0, 24000), ('tilt', -30, 30), ('low', 0, 1), ('mid', 0, 1), ('high', 0, 1), ('bpm', 30, 300), ('width', 0, 2)) v(k, a, b) loop
    if f ? key then
      if jsonb_typeof(f -> key) <> 'number' or (f ->> key)::numeric not between lo and hi then raise exception 'bad_features'; end if;
      clean := clean || jsonb_build_object(key, round((f ->> key)::numeric, 3));
    end if;
  end loop;
  insert into public.upload_features (user_id, item_key, genre, feats) values (me, left(k, 120), nullif(lower(btrim(left(coalesce(g, ''), 40))), ''), clean)
    on conflict (user_id, item_key) do update set genre = excluded.genre, feats = excluded.feats, created_at = now();
  return true;
end $$;
-- averages per genre (and 'all') across at least 3 sharing members who aren't banned or suspended
create or replace function public.learn_uploads_pool() returns jsonb language sql stable security definer set search_path = '' as $$
  with src as (
    select coalesce(u.genre, 'all') as g, u.user_id, u.feats from public.upload_features u join public.profiles p on p.id = u.user_id
    where p.learn_share and not exists (select 1 from public.user_status s where s.user_id = u.user_id and (s.banned or s.suspended))
  ), both_ as (select g, user_id, feats from src union all select 'all', user_id, feats from src where g <> 'all'),
  kv as (select g, user_id, f.key as k, (f.value #>> '{}')::numeric as v from both_, jsonb_each(both_.feats) f where jsonb_typeof(f.value) = 'number'),
  agg as (select g, k, avg(v) as a, count(distinct user_id) as n from kv group by g, k having count(distinct user_id) >= 3),
  per as (select g, jsonb_object_agg(k, round(a, 3)) || jsonb_build_object('n', min(n)) as o from agg group by g order by min(n) desc limit 200)
  select coalesce(jsonb_object_agg(g, o), '{}'::jsonb) from per
$$;
-- turning sharing off also forgets the upload numbers
create or replace function public.learn_share_forget() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.learn_share and not new.learn_share then delete from public.upload_features where user_id = new.id; end if;
  return new;
end $$;
drop trigger if exists profiles_zz_learn_forget on public.profiles;
create trigger profiles_zz_learn_forget after update of learn_share on public.profiles for each row execute function public.learn_share_forget();

-- ---------- every headphone mode is free (the plan table): the full voicing for every account and visitor ----------
-- (visitors' 72 hours are kept by the page; after them an account is needed to use the site at all)
create or replace function public.hp_voicing() returns jsonb language sql stable security definer set search_path = public as $$
  select $hp${"match":{"8d":[2.4,2.4,2.4,2.4,2.4],"shd":[0,-0.51,-0.51,-0.7,-1.65],"shdb":[0,1.36,2.93,4.38,5.52],"profile":[0,0,0,0,0]},"e8":{"xover":120,"mono":0.6,"lmF":320,"lmQ":0.6,"lmDb":-2,"hiF":7000,"hiDb":3,"room":0.35},"shd":{"t0":14,"t0b":8,"r0":1,"r0b":3,"a0":0.01,"a0p":0.035,"t1":15,"r1":0.8,"a1":0.008,"a1p":0.02,"t2":10,"t2f":16,"r2":1.5,"r2f":3,"a2":0.0015,"t3":18,"r3":1.2,"a3":0.002,"pres":0.5,"air":6,"room":0.3,"spring":0.28,"sat":0.6},"shdb":{"t0":20,"r0":2,"a0":0.02,"a0p":0.05,"t1":14,"r1":0.5,"a1":0.015,"t2":16,"t2m":8,"r2":1,"r2m":2,"a2":0.002,"t3":14,"t3h":6,"r3":0.3,"r3h":1,"a3":0.003,"tex":4,"texBase":0.3,"sat":0.5}}$hp$::jsonb
$$;
grant execute on function public.hp_voicing() to anon, authenticated;

-- ---------- grants ----------
grant execute on function public.links_ok(jsonb), public.plan_period_ok(text, text), public.ren_tier_of(uuid), public.ren_has(uuid, text), public.beta_is_open() to anon, authenticated;
grant execute on function public.request_plan(text, text), public.request_badge(text), public.decide_badge(uuid, boolean, text), public.my_plan(), public.beta_set(boolean, timestamptz),
  public.beta_join(), public.feedback_send(text, text, text, text, text, text), public.feedback_mark(bigint, text), public.my_data(), public.party_replay_save(uuid, jsonb),
  public.remix_note(uuid, text), public.member_track_stream(uuid, text, bigint), public.learn_upload_save(text, text, jsonb), public.learn_uploads_pool() to authenticated;
grant execute on function public.my_plan() to anon;
revoke execute on function public.learn_uploads_pool(), public.learn_upload_save(text, text, jsonb), public.feedback_send(text, text, text, text, text, text), public.my_data(), public.request_plan(text, text) from public, anon;
grant select on public.beta_window, public.party_replays to anon, authenticated;
grant select on public.feedback, public.upload_features to authenticated;
revoke execute on function public.member_items_alert(), public.parties_alert(), public.profile_beta_stamp(), public.learn_share_forget() from public, anon, authenticated;

-- feedback screenshots: members put them in their own folder; only the owner reads them
do $$ begin
  if to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('feedback', 'feedback', false, 5242880, array['image/png', 'image/jpeg', 'image/webp'])
      on conflict (id) do update set public = false, file_size_limit = 5242880, allowed_mime_types = array['image/png', 'image/jpeg', 'image/webp'];
  end if;
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists "sk feedback upload" on storage.objects';
    execute $p$create policy "sk feedback upload" on storage.objects for insert to authenticated with check (bucket_id = 'feedback' and split_part(name, '/', 1) = auth.uid()::text)$p$;
    execute 'drop policy if exists "sk feedback read" on storage.objects';
    execute $p$create policy "sk feedback read" on storage.objects for select to authenticated using (bucket_id = 'feedback' and (public.is_owner() or split_part(name, '/', 1) = auth.uid()::text))$p$;
  end if;
end $$;

insert into public.sk_migrations (version, name) values ('0023', 'v3_26_plans') on conflict (version) do nothing;
