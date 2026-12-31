-- migration 0027 · 3.27.2 · roles and badges: who gets Creator Studio, who sells, Supporter perks, payments that verify themselves
-- Everyone can make music here; each badge is a different role. The rules, enforced here (the app shows the same):
--   * Visitors: no account, no Studio, no uploads, no selling.
--   * Official (free) accounts, of any role: upload music, view and play any Creator Studio page, Renaissance Basic. No selling.
--   * VIP: sells (music, stems, merch) and posts magazine stories, after the Sapphire seller check. No Creator Studio.
--   * Creator and VIP Creator: Creator Studio, selling and magazine stories (VIP Creator also gets early and experimental features, in the app).
--   * Master, Alpha and Beta on their own: no Studio, no selling (they never take a paid badge's rights away). Admins likewise.
--   * The site owner (the developer) gets everything, always.
-- Selling and magazine stories go through the Sapphire seller check: it passes by itself when a page shows the person's code
-- (the server function checks), otherwise the site owner or an Admin decides within 48 hours.
-- Supporters tip the site owner (Stripe) or an artist of their choice (that artist confirms the tip). A tip gives the Supporter
-- badge for good, an IQ bonus, a 2-day IQ boost (×1.5) and 48 hours of comment priority.
-- A badge paid through Stripe at (or above) the price the site owner set is verified at once; anything else waits for the site owner.
-- Fix: theme music on the server follows the same VIP Creator perks as the app (an Alpha trial included), not the raw badge column.

alter table public.profiles add column if not exists supporter_boost_until timestamptz;
alter table public.profiles add column if not exists tip_url text;
alter table public.profiles add column if not exists member_role text;

-- ---------- roles ----------
-- the badge someone has paid for (or been given as Creator); never an Admin's or an Alpha trial's borrowed perks
create or replace function public.paid_badge(uid uuid) returns text language sql stable security definer set search_path = public as $$
  select case when uid is null then 'none' when public.is_owner_id(uid) then 'vip' else coalesce((select case
    when p.badge = 'vip' and (p.badge_until is null or p.badge_until > now()) then 'vip'
    when p.creator then 'creator'
    when p.badge in ('critic', 'creator') and (p.badge_until is null or p.badge_until > now()) then p.badge
    else 'none' end from public.profiles p where p.id = uid), 'none') end
$$;
create or replace function public.studio_ok(uid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select public.paid_badge(uid) in ('creator', 'vip')
$$;
create or replace function public.sell_ok(uid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select public.paid_badge(uid) in ('critic', 'creator', 'vip')
$$;
create or replace function public.my_roles() returns json language sql stable security definer set search_path = public as $$
  select json_build_object('badge', public.paid_badge(auth.uid()), 'studio', public.studio_ok(auth.uid()), 'sell', public.sell_ok(auth.uid()),
    'early', public.paid_badge(auth.uid()) = 'vip', 'upload', auth.uid() is not null)
$$;

create or replace function public.profiles_guard() returns trigger language plpgsql set search_path = public as $$
begin
  if current_user in ('authenticated', 'anon') and not public.is_owner() then
    if tg_op = 'INSERT' then new.iq := 1; new.badge := 'none'; new.badge_until := null; new.vinyl := null; new.theme_url := null; new.creator := false; new.storage_plus_until := null;
      new.learn_share := false; new.learn_share_at := null; new.learn_share_ver := null;
      new.storage_plus_gb := null; new.ren_tier := 'free'; new.ren_max_until := null; new.supporter_at := null; new.beta_at := null;
      new.supporter_boost_until := null; new.tip_url := null;
    else
      new.iq := old.iq; new.badge := old.badge; new.badge_until := old.badge_until; new.creator := old.creator; new.storage_plus_until := old.storage_plus_until;
      new := jsonb_populate_record(new, jsonb_build_object('resale_flags', to_jsonb(old) -> 'resale_flags'));   -- resale flags are the server's to set
      new.learn_share := old.learn_share; new.learn_share_at := old.learn_share_at; new.learn_share_ver := old.learn_share_ver;   -- 3.25.3: consent only via learn_share_set
      new.storage_plus_gb := old.storage_plus_gb; new.ren_tier := old.ren_tier; new.ren_max_until := old.ren_max_until;            -- 3.26: plans only via verified payments
      new.supporter_at := old.supporter_at; new.beta_at := old.beta_at;                                                           -- 3.26: badges only via the server
      if old.iq < public.master_at() then new.vinyl := old.vinyl; end if;
      -- 3.27.2 theme music: a Master, or the VIP Creator perks by the server's own reckoning (a paid badge, an Alpha trial), as the app shows it
      if old.iq < public.master_at() and not public.has_badge('vip') then new.theme_url := old.theme_url; end if;
      new.supporter_boost_until := old.supporter_boost_until;                                                                       -- 3.27.2: only the server boosts
      if new.tip_url is distinct from old.tip_url and new.tip_url is not null and not public.sell_ok(old.id) then new.tip_url := old.tip_url; end if;   -- tip links: sellers only
    end if;
  end if;
  if new.badge not in ('none', 'critic', 'creator', 'vip') then raise exception 'bad_badge'; end if;
  if new.vinyl is not null and new.vinyl not in ('liquid-black', 'liquid-white', 'smoke', 'royal-ore', 'platinum', 'diamond', 'onyx', 'bw-metal', 'inverted-heaven', 'aurora', 'molten-gold', 'midnight-sapphire', 'rose-quartz', 'obsidian-flame') then raise exception 'bad_vinyl'; end if;
  if new.theme_url is not null and (new.theme_url !~* '^https://[^\s"<>#]+\.(wav|mp3)(\?[^\s"<>#]*)?(#[a-z0-9=&.%_-]*)?$' or char_length(new.theme_url) > 1200) then raise exception 'theme_must_be_wav' using hint = 'Use a WAV or MP3 file.'; end if;
  if new.tip_url is not null and (new.tip_url !~ '^https://[^[:space:]<>"]{4,}$' or char_length(new.tip_url) > 500) then raise exception 'bad_tip_url' using hint = 'A tip link is an https address.'; end if;
  if new.member_role is not null and new.member_role not in ('official', 'fan', 'artist', 'beatmaker', 'producer', 'engineer', 'writer', 'creator', 'critic') then raise exception 'bad_role'; end if;
  if not public.links_ok(coalesce(new.links, '[]'::jsonb)) then raise exception 'bad_links' using hint = 'Up to 8 links, each an https address with a short label.'; end if;
  if new.makes is not null then
    new.makes := nullif(btrim(new.makes), '');
    if new.makes is not null and (tg_op = 'INSERT' or new.makes is distinct from old.makes) and not public.makes_ok(new.makes) then raise exception 'makes_not_allowed'; end if;
  end if;
  return new;
end $$;

create or replace function public.creator_pages_check() returns trigger language plpgsql security definer set search_path = public as $$
declare txt text;
begin
  if tg_op = 'UPDATE' and current_setting('sk.view', true) = '1' then new.doc := old.doc; new.public := old.public; new.updated_at := old.updated_at; return new; end if; -- a visit being counted
  if not public.is_owner() then
    if new.user_id is distinct from auth.uid() then raise exception 'not allowed'; end if;
    if not public.studio_ok(auth.uid()) then raise exception 'badge_required' using hint = 'Creator Studio is for Creator and VIP Creator badge holders.'; end if;
  end if;
  if octet_length(new.doc::text) > 300000 * public.storage_boost(new.user_id) then raise exception 'too_big'; end if;
  if jsonb_typeof(new.doc -> 'blocks') = 'array' and jsonb_array_length(new.doc -> 'blocks') > 150 then raise exception 'too_many_blocks'; end if;
  select string_agg(v, ' ') into txt from (select jsonb_path_query(new.doc, 'strict $.blocks[*].**') #>> '{}' as v) q where v is not null and char_length(v) < 4000;
  if txt is not null and (select flag from public.mod_analyze(left(txt, 20000), false, null, 0)) not in ('green') then raise exception 'flagged' using hint = 'Some text on the page didn’t pass the comment checker.'; end if;
  new.updated_at := now(); if tg_op = 'UPDATE' then new.views := old.views; end if;
  return new;
end $$;

-- selling needs a selling badge and an approved seller check (the site owner always can)
create or replace function public.can_sell(uid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select uid is not null and (public.is_owner_id(uid) or (public.sell_ok(uid) and exists (select 1 from public.seller_checks where user_id = uid and status = 'approved')))
$$;
create or replace function public.member_can_sell(uid uuid, k text) returns boolean language sql stable security definer set search_path = public as $$
  select public.is_owner_id(uid) or (public.sell_ok(uid) and exists (select 1 from public.seller_checks s where s.user_id = uid and s.status = 'approved'
    and (case k when 'project' then 'music' when 'story' then 'magazine' else 'merch' end) = any (s.kinds)))
$$;
-- music (projects) is for every account; merch and magazine stories are for sellers who passed the check for them
create or replace function public.member_items_role() returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- a member's own writes (through mem_save) are checked; the server's own jobs and the dashboard (no signed-in user) aren't
  if new.kind in ('story', 'merch') and auth.uid() is not null and not public.is_owner_id(new.user_id) then
    if not public.sell_ok(new.user_id) then raise exception 'badge_sell' using hint = 'Merch and magazine stories are for VIP, Creator and VIP Creator badge holders.'; end if;
    if not public.member_can_sell(new.user_id, new.kind) then raise exception 'seller_check' using hint = 'Pass the seller check for this first (Sapphire checks it, or the site owner within 48 hours).'; end if;
  end if;
  return new;
end $$;
drop trigger if exists member_items_role on public.member_items;
create trigger member_items_role before insert on public.member_items for each row execute function public.member_items_role();

-- ---------- the seller check: 48 hours, Sapphire first, the site owner or an Admin after ----------
create or replace function public.verify_submit(k text[], l jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.seller_checks; clean jsonb := '[]'::jsonb; e jsonb;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if not public.sell_ok(auth.uid()) then raise exception 'badge_sell' using hint = 'Selling is for VIP, Creator and VIP Creator badge holders.'; end if;
  if k is null or cardinality(k) = 0 or not (k <@ array['music', 'stems', 'merch', 'magazine']::text[]) then raise exception 'bad_kinds'; end if;
  if l is null or jsonb_typeof(l) <> 'array' or jsonb_array_length(l) = 0 or jsonb_array_length(l) > 12 then raise exception 'bad_links'; end if;
  for e in select * from jsonb_array_elements(l) loop
    if coalesce(e->>'url', '') <> '' and (e->>'url' !~ '^https://[^[:space:]<>"]{4,}$' or char_length(e->>'url') > 500) then raise exception 'bad_links'; end if;
    if coalesce(e->>'url', '') = '' and coalesce(e->>'ref', '') = '' then raise exception 'bad_links'; end if;
    clean := clean || jsonb_build_array(jsonb_build_object('site', left(coalesce(e->>'site', 'site'), 40), 'url', left(coalesce(e->>'url', ''), 500), 'ref', left(coalesce(e->>'ref', ''), 60), 'found', false));
  end loop;
  select * into r from public.seller_checks where user_id = auth.uid();
  if found and r.status = 'denied' and r.decided_at > now() - interval '7 days' then raise exception 'wait'; end if;
  insert into public.seller_checks (user_id, kinds, code, links) values (auth.uid(), k, 'sk-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8), clean)
    on conflict (user_id) do update set kinds = excluded.kinds, links = excluded.links, submitted_at = now(),
      status = case when seller_checks.status = 'approved' and excluded.kinds <@ seller_checks.kinds then 'approved' else 'pending' end,
      decided_at = case when seller_checks.status = 'approved' and excluded.kinds <@ seller_checks.kinds then seller_checks.decided_at end, note = null
    returning * into r;
  if r.status = 'pending' then perform public.dev_notify('seller', 'Seller check to review', coalesce((select display_name from public.profiles where id = auth.uid()), 'Someone') || ' asked to sell ' || array_to_string(k, ', ') || '. Sapphire checks their pages first; if it can''t confirm them, decide within 48 hours.', auth.uid()::text); end if;
  return to_jsonb(r) || jsonb_build_object('due_at', r.submitted_at + interval '48 hours');
end $$;
create or replace function public.verify_state() returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(s) || jsonb_build_object('due_at', s.submitted_at + interval '48 hours', 'can_sell', public.can_sell(auth.uid()), 'sell_badge', public.sell_ok(auth.uid())) from public.seller_checks s where s.user_id = auth.uid()
$$;
create or replace function public.verify_list() returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(to_jsonb(s) || jsonb_build_object('name', p.display_name, 'due_at', s.submitted_at + interval '48 hours', 'can_sell_badge', public.sell_ok(s.user_id)) order by s.status = 'pending' desc, s.submitted_at)
    from public.seller_checks s left join public.profiles p on p.id = s.user_id where s.status = 'pending' or s.decided_at > now() - interval '30 days'), '[]'::jsonb);
end $$;
create or replace function public.verify_decide(uid uuid, ok boolean, n text) returns void language plpgsql security definer set search_path = public as $$
declare was text;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  if not public.is_owner() then perform public.admin_target_ok(uid); end if;
  select status into was from public.seller_checks where user_id = uid; if not found then return; end if;   -- nothing to decide (as before)
  update public.seller_checks set status = case when ok then 'approved' else 'denied' end, decided_at = now(), note = nullif(left(coalesce(n, ''), 500), '') where user_id = uid;
  if not public.is_owner() then perform public.admin_log(case when ok then 'seller_approve' else 'seller_deny' end, uid, 'seller', n, jsonb_build_object('status', was)); end if;
  insert into public.user_notifications (user_id, kind, title, body, link) values (uid, 'system', case when ok then 'Seller check passed' else 'Seller check not passed' end,
    case when ok then 'You can sell and post the things you asked for.' else left(coalesce(nullif(n, ''), 'Check your links and try again in 7 days.'), 300) end, '#/settings');
end $$;
-- the server function records what each public page showed; a page showing the code passes the check by itself
create or replace function public.svc_verify_found(uid uuid, l jsonb) returns void language plpgsql security definer set search_path = public as $$
begin
  if jsonb_typeof(l) <> 'array' or jsonb_array_length(l) > 12 then return; end if;
  update public.seller_checks set links = l where user_id = uid;
  if exists (select 1 from jsonb_array_elements(l) e where (e->>'found')::boolean is true) and public.sell_ok(uid)
     and exists (select 1 from public.seller_checks where user_id = uid and status = 'pending') then
    update public.seller_checks set status = 'approved', decided_at = now(), note = 'Sapphire found your code on your page.' where user_id = uid;
    insert into public.user_notifications (user_id, kind, title, body, link) values (uid, 'system', 'Seller check passed', 'Sapphire found your code on your page. You can sell and post the things you asked for.', '#/settings');
    update public.dev_notifications set read = true where kind = 'seller' and ref = uid::text;
  end if;
end $$;

-- ---------- Supporters ----------
create table if not exists public.artist_tips (
  id bigserial primary key, artist_id uuid not null references auth.users on delete cascade, supporter_id uuid not null references auth.users on delete cascade,
  created_at timestamptz not null default now());
create index if not exists artist_tips_artist on public.artist_tips (artist_id, created_at desc);
create index if not exists artist_tips_supporter on public.artist_tips (supporter_id, created_at desc);
alter table public.artist_tips enable row level security;
drop policy if exists "tips seen by both" on public.artist_tips;
create policy "tips seen by both" on public.artist_tips for select to authenticated using (artist_id = (select auth.uid()) or supporter_id = (select auth.uid()) or (select public.is_owner()));
revoke all on public.artist_tips from anon, authenticated; grant select on public.artist_tips to authenticated;
insert into public.iq_rules (kind, points, max_points, daily_cap) values ('tip_bonus', 100, 500, 1), ('x_supporter', 1.5, null, 0) on conflict (kind) do nothing;
-- the perks of one tip: the badge for good, an IQ bonus (once a day), a 2-day boost and 48 hours of comment priority
create or replace function public.supporter_grant(uid uuid, r text) returns void language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, display_name) values (uid, 'Listener') on conflict (id) do nothing;
  update public.profiles set supporter_at = coalesce(supporter_at, now()), supporter_boost_until = greatest(coalesce(supporter_boost_until, now()), now() + interval '48 hours') where id = uid;
  perform public.iq_award(uid, 'tip_bonus', public.iq_pts('tip_bonus', 0), r);
end $$;
revoke execute on function public.supporter_grant(uuid, text) from public, anon, authenticated;
-- an artist confirms a tip they received (through their own tip link): at most once a week per supporter, 20 a day
create or replace function public.tip_confirm(supporter uuid) returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'signin'; end if;
  if supporter is null or supporter = me then raise exception 'bad_supporter'; end if;
  if not public.is_owner() and not (public.sell_ok(me) and (select tip_url from public.profiles where id = me) is not null) then raise exception 'no_tip_link' using hint = 'Add a tip link to your profile first (sellers only).'; end if;
  if not exists (select 1 from public.profiles where id = supporter) then raise exception 'not_found'; end if;
  if exists (select 1 from public.artist_tips where artist_id = me and supporter_id = supporter and created_at > now() - interval '7 days') then raise exception 'tip_week' using hint = 'You confirmed a tip from them this week.'; end if;
  if not public.is_owner() and (select count(*) from public.artist_tips where artist_id = me and created_at > now() - interval '1 day') >= 20 then raise exception 'tip_day'; end if;
  insert into public.artist_tips (artist_id, supporter_id) values (me, supporter);
  perform public.supporter_grant(supporter, 'tip:' || me::text || ':' || to_char(now() at time zone 'utc', 'YYYY-MM-DD'));
  insert into public.user_notifications (user_id, kind, title, body, link) values (supporter, 'system', 'Thank you for your tip',
    coalesce((select display_name from public.profiles where id = me), 'An artist') || ' confirmed your tip. You''re a Supporter: an IQ bonus, a 2-day IQ boost and 48 hours of comment priority.', '#/settings');
  return json_build_object('ok', true);
end $$;

create or replace function public.iq_award(uid uuid, k text, pts real, r text default null) returns real language plpgsql security definer set search_path = public as $$
declare cap int; n int; mult real := 1; b text; bu timestamptz; got real; d0 timestamptz := date_trunc('day', now() at time zone 'utc') at time zone 'utc';
begin
  if uid is null or pts is null or pts = 0 then return 0; end if;
  select daily_cap into cap from public.iq_rules where kind = k; if not found then return 0; end if;
  if cap > 0 then select count(*) into n from public.iq_events where user_id = uid and kind = k and created_at >= d0; if n >= cap then return 0; end if; end if;
  if r is not null and exists (select 1 from public.iq_events where user_id = uid and kind = k and ref = r) then return 0; end if;
  insert into public.profiles (id, display_name) values (uid, 'Listener') on conflict (id) do nothing;
  b := public.eff_badge(uid);
  if pts > 0 and b <> 'none' then mult := coalesce((select points from public.iq_rules where kind = 'x_' || b), 1); end if;
  -- 3.27.2 a Supporter's 2-day boost, on top of any badge
  if pts > 0 and exists (select 1 from public.profiles where id = uid and supporter_boost_until > now()) then mult := mult * coalesce((select points from public.iq_rules where kind = 'x_supporter'), 1.5); end if;
  got := round((pts * mult)::numeric, 1);
  insert into public.iq_events (user_id, kind, points, ref) values (uid, k, got, r);
  update public.profiles set iq = greatest(1, iq + got) where id = uid;
  if k <> 'streak7' and got > 0
     and (select count(distinct (created_at at time zone 'utc')::date) from public.iq_events where user_id = uid and points > 0 and created_at >= d0 - interval '6 days') >= 7
     and not exists (select 1 from public.iq_events where user_id = uid and kind = 'streak7' and created_at > now() - interval '7 days') then
    perform public.iq_award(uid, 'streak7', public.iq_pts('streak7', 0), null);
  end if;
  return got;
end $$;

-- ---------- payments that verify themselves ----------
create table if not exists public.tier_floors (tier text not null, period text not null check (period in ('month', 'year', 'once')), cents int not null check (cents >= 0), updated_at timestamptz not null default now(), primary key (tier, period));
alter table public.tier_floors enable row level security;
drop policy if exists "floors owner" on public.tier_floors; create policy "floors owner" on public.tier_floors for select to authenticated using ((select public.is_owner()));
revoke all on public.tier_floors from anon, authenticated; grant select on public.tier_floors to authenticated;
-- the site owner's prices (from Dev tools → Prices), in cents: a payment at or above one is verified at once
create or replace function public.tier_floor_set(f jsonb) returns int language plpgsql security definer set search_path = public as $$
declare e jsonb; n int := 0;
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  if jsonb_typeof(f) <> 'array' or jsonb_array_length(f) > 40 then raise exception 'bad_floors'; end if;
  for e in select * from jsonb_array_elements(f) loop
    if coalesce(e->>'tier', '') = '' or coalesce(e->>'period', '') not in ('month', 'year', 'once') or (e->>'cents') is null then continue; end if;
    if (e->>'cents')::int <= 0 then delete from public.tier_floors where tier = e->>'tier' and period = e->>'period'; continue; end if;
    insert into public.tier_floors (tier, period, cents) values (left(e->>'tier', 20), e->>'period', (e->>'cents')::int)
      on conflict (tier, period) do update set cents = excluded.cents, updated_at = now(); n := n + 1;
  end loop;
  return n;
end $$;
create or replace function public.decide_badge(rid uuid, ok boolean, why text) returns void language plpgsql security definer set search_path = public as $$
declare r public.badge_requests; p public.profiles; days int; gb int; msg text;
begin
  -- 3.27.2 the site owner decides; a payment Stripe confirmed at the right price is decided by stripe_paid (sk.svc_grant, set only inside it)
  if not public.is_owner() and coalesce(current_setting('sk.svc_grant', true), '') <> '1' then raise exception 'not allowed'; end if;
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
      perform public.supporter_grant(r.user_id, 'tip:' || rid::text);
      msg := 'Thank you for supporting sapphirekeep. Your Supporter badge is yours for good, with an IQ bonus, a 2-day IQ boost and 48 hours of comment priority.';
    else
      update public.profiles set badge = r.tier,
        badge_until = (case when p.badge = r.tier and p.badge_until > now() then p.badge_until else now() end) + make_interval(days => days) where id = r.user_id;
      msg := 'Your badge is on' || case when r.period = 'year' then ' for a year' else '' end || '. Thank you for supporting sapphirekeep.';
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
-- a badge request Stripe marked paid: verified at once when the amount reaches the site owner's price (any tip counts)
create or replace function public.badge_requests_autogrant() returns trigger language plpgsql security definer set search_path = public as $$
declare fl int;
begin
  if new.status <> 'paid' or new.stripe_session is null or (tg_op = 'UPDATE' and old.status = 'paid') then return null; end if;
  fl := case when new.tier = 'tip' then 1 else (select cents from public.tier_floors where tier = new.tier and period = new.period) end;
  if fl is null or coalesce(new.amount, 0) < fl then return null; end if;
  perform set_config('sk.svc_grant', '1', true);
  perform public.decide_badge(new.id, true, 'Paid with Stripe');
  perform set_config('sk.svc_grant', '', true);
  return null;
end $$;
drop trigger if exists badge_requests_autogrant on public.badge_requests;
create trigger badge_requests_autogrant after insert or update of status on public.badge_requests for each row execute function public.badge_requests_autogrant();

-- Stripe's confirmation: recorded, and either verified at once (above) or left for the site owner, who is told which
create or replace function public.stripe_paid(rid uuid, sess text, cust text, amt int, cur text, mail text) returns void language plpgsql security definer set search_path = public as $$
declare r public.badge_requests; who text;
begin
  update public.badge_requests set status = case when status in ('started', 'claimed') then 'paid' else status end,
    stripe_session = coalesce(stripe_session, sess), stripe_customer = coalesce(cust, stripe_customer), amount = amt, currency = cur, email = coalesce(mail, email),
    paid_at = coalesce(paid_at, now()), due_at = coalesce(due_at, now() + interval '48 hours') where id = rid returning * into r;
  if not found then perform public.dev_notify('order', 'Stripe payment with an unknown badge request', coalesce(mail, 'Someone') || ' paid ' || coalesce(amt, 0) / 100.0 || ' ' || upper(coalesce(cur, '')) || '. Check Stripe.', sess); return; end if;
  select * into r from public.badge_requests where id = rid;   -- the trigger may have verified it already
  who := coalesce((select display_name from public.profiles where id = r.user_id), coalesce(mail, 'A listener'));
  if r.status = 'approved' then perform public.dev_notify('badge', 'Badge paid and verified', who || ' paid for ' || public.tier_name(r.tier) || ' through Stripe; it''s on.', null);
  elsif r.status = 'paid' then perform public.dev_notify('badge', 'Stripe confirmed a badge payment', who || ' paid for ' || public.tier_name(r.tier) || ' (below your price, or no price set in Dev tools → Prices). Verify by ' || to_char(r.due_at at time zone 'utc', 'Mon DD HH24:MI') || ' UTC.', rid::text); end if;
end $$;

create or replace function public.stripe_renewal(cust text, sess text, amt int, cur text, mail text) returns void language plpgsql security definer set search_path = public as $$
declare last public.badge_requests; rid uuid; who text; st text;
begin
  select * into last from public.badge_requests where stripe_customer = cust and status in ('approved', 'paid') and period <> 'once' order by created_at desc limit 1;
  if not found then perform public.dev_notify('order', 'Subscription renewal from an unknown customer', coalesce(mail, cust) || ' renewed. Check Stripe.', sess); return; end if;
  insert into public.badge_requests (user_id, tier, period, status, renewal, email, amount, currency, stripe_session, stripe_customer, paid_at, due_at)
    values (last.user_id, last.tier, last.period, 'paid', true, coalesce(mail, last.email), amt, cur, sess, cust, now(), now() + interval '48 hours') on conflict (stripe_session) do nothing returning id into rid;
  if rid is null then return; end if;
  select status into st from public.badge_requests where id = rid;   -- verified already when it was paid at the price
  who := coalesce((select display_name from public.profiles where id = last.user_id), 'A listener');
  if st = 'approved' then perform public.dev_notify('badge', 'Badge renewed and verified', who || ' renewed ' || public.tier_name(last.tier) || ' for another ' || case when last.period = 'year' then 'year' else 'month' end || '; it''s on.', null);
  else perform public.dev_notify('badge', 'Badge renewal to verify', who || ' renewed ' || public.tier_name(last.tier) || ' for another ' || case when last.period = 'year' then 'year' else 'month' end || '.', rid::text); end if;
end $$;

-- ---------- grants ----------
revoke execute on function public.paid_badge(uuid), public.studio_ok(uuid), public.sell_ok(uuid), public.member_items_role(), public.badge_requests_autogrant() from public, anon;
grant execute on function public.paid_badge(uuid), public.studio_ok(uuid), public.sell_ok(uuid) to authenticated;
revoke execute on function public.my_roles(), public.tip_confirm(uuid), public.tier_floor_set(jsonb) from public, anon;
grant execute on function public.my_roles(), public.tip_confirm(uuid), public.tier_floor_set(jsonb) to authenticated;
revoke execute on function public.svc_verify_found(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.svc_verify_found(uuid, jsonb) to service_role;

insert into public.sk_migrations (version, name) values ('0027', 'v3_27_2_roles') on conflict (version) do nothing;
