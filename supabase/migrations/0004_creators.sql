-- ============================================================================
-- migration 0004 · 3.14–3.18 · Creator applications, follows, notifications, Creator Studio and Dashboard, community lyrics, check-ins, cloud space, headphone voicing
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- ============================================================================
-- Creator applications, follows, notifications, Creator Studio pages, Creator Dashboard
-- ============================================================================
create table if not exists public.user_notifications (
  id bigserial primary key, user_id uuid not null references auth.users on delete cascade, from_user uuid references auth.users on delete set null,
  kind text not null default 'creator', title text not null, body text, link text, created_at timestamptz not null default now(), read boolean not null default false
);
create index if not exists user_notifications_user on public.user_notifications (user_id, created_at desc);
create table if not exists public.follows (follower uuid not null default auth.uid() references auth.users on delete cascade, followee uuid not null references auth.users on delete cascade, created_at timestamptz not null default now(), primary key (follower, followee), check (follower <> followee));
create index if not exists follows_followee on public.follows (followee);
create table if not exists public.creator_sends (id bigserial primary key, user_id uuid not null references auth.users on delete cascade, audience text not null, title text not null, count int not null default 0, created_at timestamptz not null default now());
create table if not exists public.creator_applications (
  id uuid primary key default gen_random_uuid(), user_id uuid not null default auth.uid() references auth.users on delete cascade,
  email text not null check (char_length(email) <= 200), links text not null default '' check (char_length(links) <= 1000),
  statement text not null check (char_length(statement) between 20 and 2000),
  status text not null default 'pending' check (status in ('pending', 'approved', 'declined')), note text,
  created_at timestamptz not null default now(), decided_at timestamptz
);
create table if not exists public.creator_pages (user_id uuid primary key default auth.uid() references auth.users on delete cascade, doc jsonb not null default '{}'::jsonb, public boolean not null default false, views int not null default 0, updated_at timestamptz not null default now());
create table if not exists public.creator_data (user_id uuid primary key default auth.uid() references auth.users on delete cascade, socials jsonb not null default '[]'::jsonb, stats jsonb not null default '[]'::jsonb, updated_at timestamptz not null default now());

-- apply for the Creator badge (it isn't sold)
create or replace function public.apply_creator(mail text, lnks text, stmt text) returns uuid language plpgsql security definer set search_path = public as $$
declare aid uuid; who text;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'blocked'; end if;
  if mail !~* '^[^\s@]+@[^\s@]+\.[^\s@]+$' then raise exception 'bad_email'; end if;
  if exists (select 1 from public.creator_applications where user_id = auth.uid() and status = 'pending') then raise exception 'already_applied'; end if;
  if (select flag from public.mod_analyze(stmt, false, null, 0)) <> 'green' then raise exception 'flagged'; end if;
  insert into public.creator_applications (user_id, email, links, statement) values (auth.uid(), trim(mail), left(coalesce(lnks, ''), 1000), left(stmt, 2000)) returning id into aid;
  who := coalesce((select display_name from public.profiles where id = auth.uid()), 'A listener');
  perform public.dev_notify('apply', 'Creator application', who || ' applied for the Creator badge.', aid::text);
  return aid;
end $$;
create or replace function public.decide_application(aid uuid, ok boolean, why text) returns void language plpgsql security definer set search_path = public as $$
declare a public.creator_applications;
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  select * into a from public.creator_applications where id = aid for update; if not found then raise exception 'not found'; end if;
  update public.creator_applications set status = case when ok then 'approved' else 'declined' end, note = left(coalesce(why, ''), 300), decided_at = now() where id = aid;
  if ok then
    insert into public.profiles (id, display_name) values (a.user_id, 'Listener') on conflict (id) do nothing;
    update public.profiles set creator = true where id = a.user_id;
    insert into public.moderation_log (user_id, action, why) values (a.user_id, 'badge', 'Creator approved');
    insert into public.user_notifications (user_id, kind, title, body, link) values (a.user_id, 'system', 'You’re a Creator', 'Your application was approved. The Creator Dashboard is open for you.', '#/studio');
  else insert into public.user_notifications (user_id, kind, title, body) values (a.user_id, 'system', 'Creator application', left(coalesce(why, 'Not approved this time.'), 300)); end if;
  update public.dev_notifications set read = true where ref = aid::text;
end $$;

-- creators notify their followers, friends (people who follow each other), both, or the followers who engaged with one song
create or replace function public.notify_audience(aud text, track text, ttl text, msg text, lnk text) returns int language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); n int;
begin
  if me is null or not public.has_badge('creator') then raise exception 'badge_required'; end if;
  if not public.can_post() then raise exception 'blocked'; end if;
  if aud not in ('followers', 'friends', 'both', 'song') then raise exception 'bad_audience'; end if;
  if (select count(*) from public.creator_sends where user_id = me and created_at > now() - interval '1 day') >= 10 then raise exception 'send_limit' using hint = 'Up to 10 notifications a day.'; end if;
  ttl := left(trim(coalesce(ttl, '')), 120); msg := left(trim(coalesce(msg, '')), 500); lnk := nullif(trim(coalesce(lnk, '')), '');
  if ttl = '' then raise exception 'empty'; end if;
  if (select flag from public.mod_analyze(ttl || '. ' || msg, false, null, 0)) <> 'green' then raise exception 'flagged'; end if;
  if lnk is not null and lnk !~ '^(https://[^\s"<>]+|#/[A-Za-z0-9/_.?=&%-]*)$' then raise exception 'bad_link'; end if;
  insert into public.user_notifications (user_id, from_user, kind, title, body, link)
  select x.id, me, 'creator', ttl, msg, lnk from (
    select f.follower as id from public.follows f where f.followee = me and (
      aud = 'both'
      or (aud = 'friends' and exists (select 1 from public.follows g where g.follower = me and g.followee = f.follower))
      or (aud = 'followers' and not exists (select 1 from public.follows g where g.follower = me and g.followee = f.follower))
      or (aud = 'song' and (exists (select 1 from public.comments c where c.user_id = f.follower and c.track_key = track) or exists (select 1 from public.ratings r where r.user_id = f.follower and r.track_key = track))))
  ) x where x.id <> me;
  get diagnostics n = row_count;
  insert into public.creator_sends (user_id, audience, title, count) values (me, aud, ttl, n);
  return n;
end $$;

-- Creator Studio pages: VIP Creator only; checked on the server
create or replace function public.creator_pages_check() returns trigger language plpgsql security definer set search_path = public as $$
declare txt text;
begin
  if tg_op = 'UPDATE' and current_setting('sk.view', true) = '1' then new.doc := old.doc; new.public := old.public; new.updated_at := old.updated_at; return new; end if; -- a visit being counted
  if not public.is_owner() then
    if new.user_id is distinct from auth.uid() then raise exception 'not allowed'; end if;
    if not public.has_badge('vip') then raise exception 'badge_required' using hint = 'Creator Studio is a VIP Creator tool.'; end if;
  end if;
  if octet_length(new.doc::text) > 300000 * public.storage_boost(new.user_id) then raise exception 'too_big'; end if;
  if jsonb_typeof(new.doc -> 'blocks') = 'array' and jsonb_array_length(new.doc -> 'blocks') > 150 then raise exception 'too_many_blocks'; end if;
  select string_agg(v, ' ') into txt from (select jsonb_path_query(new.doc, 'strict $.blocks[*].**') #>> '{}' as v) q where v is not null and char_length(v) < 4000;
  if txt is not null and (select flag from public.mod_analyze(left(txt, 20000), false, null, 0)) not in ('green') then raise exception 'flagged' using hint = 'Some text on the page didn’t pass the comment checker.'; end if;
  new.updated_at := now(); if tg_op = 'UPDATE' then new.views := old.views; end if;
  return new;
end $$;
drop trigger if exists creator_pages_check on public.creator_pages;
create trigger creator_pages_check before insert or update on public.creator_pages for each row execute function public.creator_pages_check();
create or replace function public.studio_view(uid uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  perform set_config('sk.view', '1', true);
  update public.creator_pages set views = views + 1 where user_id = uid and public and uid is distinct from auth.uid();
  perform set_config('sk.view', '', true);
end $$;
create or replace function public.creator_data_check() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.user_id is distinct from auth.uid() then raise exception 'not allowed'; end if;
  if not public.has_badge('creator') then raise exception 'badge_required'; end if;
  if octet_length(new.socials::text) + octet_length(new.stats::text) > 250000 * public.storage_boost(new.user_id) then raise exception 'too_big'; end if;
  new.updated_at := now(); return new;
end $$;
drop trigger if exists creator_data_check on public.creator_data;
create trigger creator_data_check before insert or update on public.creator_data for each row execute function public.creator_data_check();

-- Creator Dashboard numbers: the last 30 days on Sapphire
create or replace function public.creator_insights() returns json language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid(); out json;
begin
  if me is null or not public.has_badge('creator') then raise exception 'badge_required'; end if;
  select json_build_object(
    'days', (select json_agg(json_build_object('d', to_char(d, 'YYYY-MM-DD'),
        'posts', (select count(*) from public.comments c where c.user_id = me and not c.hidden and c.created_at >= d and c.created_at < d + interval '1 day'),
        'replies', (select count(*) from public.comments c join public.comments m on c.parent_id = m.id where m.user_id = me and c.user_id <> me and not c.hidden and c.created_at >= d and c.created_at < d + interval '1 day'),
        'follows', (select count(*) from public.follows f where f.followee = me and f.created_at >= d and f.created_at < d + interval '1 day')) order by d)
      from generate_series(date_trunc('day', now()) - interval '29 days', date_trunc('day', now()), interval '1 day') d),
    'top', (select coalesce(json_agg(t), '[]'::json) from (select m.id, m.track_key, left(m.body, 200) as body, m.created_at,
        (select count(*) from public.comments c where c.parent_id = m.id and c.user_id <> me and not c.hidden) as replies
        from public.comments m where m.user_id = me and m.parent_id is null and not m.hidden order by replies desc, m.created_at desc limit 5) t),
    'reviews', (select count(*) from public.reviews where user_id = me and not hidden),
    'notes', (select count(*) from public.lyric_notes where user_id = me and not hidden),
    'followers', (select count(*) from public.follows where followee = me),
    'following', (select count(*) from public.follows where follower = me),
    'friends', (select count(*) from public.follows f join public.follows g on g.follower = me and g.followee = f.follower where f.followee = me),
    'views', coalesce((select views from public.creator_pages where user_id = me), 0),
    'sends', (select coalesce(json_agg(s), '[]'::json) from (select audience, title, count, created_at from public.creator_sends where user_id = me order by created_at desc limit 10) s)
  ) into out;
  return out;
end $$;

-- remove your own comment (or any, as the owner); comments with replies keep their place as "removed"
create or replace function public.remove_comment(cid uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.comments where id = cid and (user_id = auth.uid() or public.is_owner())) then raise exception 'not allowed'; end if;
  if exists (select 1 from public.comments where parent_id = cid) then update public.comments set body = '(removed)', action = 'removed', words = null where id = cid;
  else delete from public.comments where id = cid; end if;
end $$;
-- owner: clear someone's strikes, lift a ban or suspension
create or replace function public.mod_reset(uid uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  update public.user_status set yellows = 0, warnings = 0, timeouts = 0, banned = false, suspended = false, aggressive = false, timeout_until = null, watch_until = null, updated_at = now() where user_id = uid;
  insert into public.moderation_log (user_id, action, why) values (uid, 'reset', 'Cleared by the owner');
end $$;
create or replace function public.mod_ban(uid uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  insert into public.user_status (user_id, banned) values (uid, true) on conflict (user_id) do update set banned = true, updated_at = now();
  insert into public.moderation_log (user_id, action, why) values (uid, 'ban', 'Banned by the owner');
end $$;

-- ---------- ratings summary ----------
create or replace view public.rating_stats with (security_invoker = true) as
  select track_key, round(avg(stars)::numeric, 2) as average, count(*) as ratings from public.ratings group by track_key;

-- ---------- row-level security: who can read and write what ----------
alter table public.profiles enable row level security;
alter table public.owners enable row level security;
alter table public.comments enable row level security;
alter table public.ratings enable row level security;
alter table public.moderation_terms enable row level security;
alter table public.user_status enable row level security;
alter table public.moderation_log enable row level security;

drop policy if exists "profiles read" on public.profiles;       create policy "profiles read" on public.profiles for select using (true);
drop policy if exists "profiles own" on public.profiles;        create policy "profiles own" on public.profiles for insert to authenticated with check (id = auth.uid());
drop policy if exists "profiles edit" on public.profiles;       create policy "profiles edit" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
drop policy if exists "owners read" on public.owners;           create policy "owners read" on public.owners for select using (user_id = auth.uid() or public.is_owner());
drop policy if exists "comments read" on public.comments;       create policy "comments read" on public.comments for select using (not hidden or user_id = auth.uid() or public.is_owner());
drop policy if exists "comments post" on public.comments;       create policy "comments post" on public.comments for insert to authenticated with check (user_id = auth.uid() and public.can_post());
drop policy if exists "comments owner" on public.comments;      create policy "comments owner" on public.comments for update to authenticated using (public.is_owner()) with check (public.is_owner());
drop policy if exists "ratings read" on public.ratings;         create policy "ratings read" on public.ratings for select using (true);
drop policy if exists "ratings add" on public.ratings;          create policy "ratings add" on public.ratings for insert to authenticated with check (user_id = auth.uid() and public.can_post());
drop policy if exists "ratings change" on public.ratings;       create policy "ratings change" on public.ratings for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid() and public.can_post());
drop policy if exists "ratings remove" on public.ratings;       create policy "ratings remove" on public.ratings for delete to authenticated using (user_id = auth.uid());
drop policy if exists "terms owner" on public.moderation_terms; create policy "terms owner" on public.moderation_terms for all to authenticated using (public.is_owner()) with check (public.is_owner());
drop policy if exists "status read" on public.user_status;      create policy "status read" on public.user_status for select using (user_id = auth.uid() or public.is_owner());
drop policy if exists "log owner" on public.moderation_log;     create policy "log owner" on public.moderation_log for select using (public.is_owner());
alter table public.user_notifications enable row level security;
alter table public.follows enable row level security;
alter table public.creator_sends enable row level security;
alter table public.creator_applications enable row level security;
alter table public.creator_pages enable row level security;
alter table public.creator_data enable row level security;
drop policy if exists "unotes own" on public.user_notifications;   create policy "unotes own" on public.user_notifications for select using (user_id = auth.uid());
drop policy if exists "unotes read" on public.user_notifications;  create policy "unotes read" on public.user_notifications for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "unotes del" on public.user_notifications;   create policy "unotes del" on public.user_notifications for delete to authenticated using (user_id = auth.uid());
drop policy if exists "follows read" on public.follows;            create policy "follows read" on public.follows for select using (true);
drop policy if exists "follows add" on public.follows;             create policy "follows add" on public.follows for insert to authenticated with check (follower = auth.uid() and followee <> auth.uid());
drop policy if exists "follows remove" on public.follows;          create policy "follows remove" on public.follows for delete to authenticated using (follower = auth.uid());
drop policy if exists "sends own" on public.creator_sends;         create policy "sends own" on public.creator_sends for select using (user_id = auth.uid() or public.is_owner());
drop policy if exists "apps read" on public.creator_applications;  create policy "apps read" on public.creator_applications for select using (user_id = auth.uid() or public.is_owner());
drop policy if exists "pages read" on public.creator_pages;        create policy "pages read" on public.creator_pages for select using (public or user_id = auth.uid() or public.is_owner());
drop policy if exists "pages add" on public.creator_pages;         create policy "pages add" on public.creator_pages for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "pages edit" on public.creator_pages;        create policy "pages edit" on public.creator_pages for update to authenticated using (user_id = auth.uid() or public.is_owner()) with check (user_id = auth.uid() or public.is_owner());
drop policy if exists "pages remove" on public.creator_pages;      create policy "pages remove" on public.creator_pages for delete to authenticated using (user_id = auth.uid() or public.is_owner());
drop policy if exists "cdata own" on public.creator_data;          create policy "cdata own" on public.creator_data for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
alter table public.badge_requests enable row level security;
alter table public.dev_notifications enable row level security;
alter table public.orders enable row level security;
drop policy if exists "requests read" on public.badge_requests;  create policy "requests read" on public.badge_requests for select using (user_id = auth.uid() or public.is_owner());
drop policy if exists "devnotes owner" on public.dev_notifications; create policy "devnotes owner" on public.dev_notifications for select using (public.is_owner());
drop policy if exists "devnotes read" on public.dev_notifications;  create policy "devnotes read" on public.dev_notifications for update to authenticated using (public.is_owner()) with check (public.is_owner());
drop policy if exists "orders owner" on public.orders;            create policy "orders owner" on public.orders for select using (public.is_owner());
alter table public.iq_rules enable row level security;
alter table public.iq_events enable row level security;
alter table public.reviews enable row level security;
alter table public.lyric_notes enable row level security;
drop policy if exists "rules read" on public.iq_rules;         create policy "rules read" on public.iq_rules for select using (true);
drop policy if exists "rules owner" on public.iq_rules;        create policy "rules owner" on public.iq_rules for all to authenticated using (public.is_owner()) with check (public.is_owner());
drop policy if exists "iq read" on public.iq_events;           create policy "iq read" on public.iq_events for select using (user_id = auth.uid() or public.is_owner());
drop policy if exists "reviews read" on public.reviews;        create policy "reviews read" on public.reviews for select using (not hidden or user_id = auth.uid() or public.is_owner());
drop policy if exists "reviews post" on public.reviews;        create policy "reviews post" on public.reviews for insert to authenticated with check (user_id = auth.uid() and public.can_post() and public.has_badge('critic'));
drop policy if exists "reviews remove" on public.reviews;      create policy "reviews remove" on public.reviews for delete to authenticated using (user_id = auth.uid() or public.is_owner());
drop policy if exists "reviews owner" on public.reviews;       create policy "reviews owner" on public.reviews for update to authenticated using (public.is_owner()) with check (public.is_owner());
drop policy if exists "notes read" on public.lyric_notes;      create policy "notes read" on public.lyric_notes for select using (not hidden or user_id = auth.uid() or public.is_owner());
drop policy if exists "notes post" on public.lyric_notes;      create policy "notes post" on public.lyric_notes for insert to authenticated with check (user_id = auth.uid() and public.can_post() and public.has_badge('creator'));
drop policy if exists "notes remove" on public.lyric_notes;    create policy "notes remove" on public.lyric_notes for delete to authenticated using (user_id = auth.uid() or public.is_owner());
drop policy if exists "notes owner" on public.lyric_notes;     create policy "notes owner" on public.lyric_notes for update to authenticated using (public.is_owner()) with check (public.is_owner());

grant usage on schema public to anon, authenticated;
grant select on public.profiles, public.comments, public.ratings, public.rating_stats to anon, authenticated;
grant insert, update on public.profiles to authenticated;
grant insert, update on public.comments to authenticated;
grant insert, update, delete on public.ratings to authenticated;
grant select on public.owners, public.user_status, public.moderation_log to authenticated;
grant select, insert, update, delete on public.moderation_terms to authenticated;
grant execute on function public.my_status(), public.remove_comment(uuid), public.mod_reset(uuid), public.mod_ban(uuid), public.is_owner() to authenticated;
grant select on public.iq_rules, public.reviews, public.lyric_notes to anon, authenticated;
grant select on public.iq_events to authenticated;
grant insert, update, delete on public.iq_rules to authenticated;
grant insert, delete, update on public.reviews, public.lyric_notes to authenticated;
grant usage on sequence public.iq_events_id_seq to authenticated;
grant execute on function public.iq_listen(text), public.grant_badge(uuid, text, timestamptz), public.iq_adjust(uuid, real, text), public.has_badge(text), public.master_at() to authenticated;
grant select on public.badge_requests to authenticated;
grant select, update, delete on public.user_notifications to authenticated;
grant select on public.follows, public.creator_pages to anon, authenticated;
grant insert, delete on public.follows to authenticated;
grant select on public.creator_sends, public.creator_applications to authenticated;
grant insert, update, delete on public.creator_pages to authenticated;
grant select, insert, update on public.creator_data to authenticated;
grant usage on sequence public.user_notifications_id_seq, public.creator_sends_id_seq to authenticated;
grant execute on function public.apply_creator(text, text, text), public.decide_application(uuid, boolean, text), public.notify_audience(text, text, text, text, text), public.creator_insights(), public.studio_view(uuid), public.eff_badge(uuid) to authenticated;
grant execute on function public.studio_view(uuid), public.eff_badge(uuid) to anon;
grant select, update on public.dev_notifications, public.orders to authenticated;
grant execute on function public.request_badge(text), public.claim_badge_paid(uuid), public.decide_badge(uuid, boolean, text) to authenticated;
revoke execute on function public.stripe_paid(uuid, text, text, int, text, text), public.stripe_renewal(text, text, int, text, text), public.stripe_order(text, text, text, int, text), public.dev_notify(text, text, text, text) from public, anon, authenticated;
do $$ begin if exists (select 1 from pg_roles where rolname = 'service_role') then
  grant execute on function public.stripe_paid(uuid, text, text, int, text, text), public.stripe_renewal(text, text, int, text, text), public.stripe_order(text, text, text, int, text) to service_role;
end if; end $$;
-- ---------- community lyrics: badge holders post or fix lyrics; 40% fit or more goes up at once ----------
create table if not exists public.lyric_edits (
  id uuid primary key default gen_random_uuid(), track_key text not null check (length(track_key) between 1 and 200),
  user_id uuid not null default auth.uid() references auth.users on delete cascade, body text not null check (length(body) between 1 and 12000),
  sync jsonb, score int check (score between 0 and 100), parts jsonb, status text not null default 'denied' check (status in ('applied', 'denied', 'review', 'approved', 'declined', 'reverted')),
  why text, note text, created_at timestamptz not null default now(), decided_at timestamptz
);
create index if not exists lyric_edits_key on public.lyric_edits (track_key, status, created_at);
alter table public.lyric_edits enable row level security;
drop policy if exists "lyrics read" on public.lyric_edits; create policy "lyrics read" on public.lyric_edits for select using (status in ('applied', 'approved') or user_id = auth.uid() or public.is_owner());
grant select on public.lyric_edits to anon, authenticated;
-- the fit score is measured in the poster's browser (the server can't listen to audio), so badges, daily limits, the checker and the owner's revert keep it honest
create or replace function public.submit_lyrics(k text, body text, fit int, parts jsonb, s jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); own boolean := public.is_owner(); st text; m record; lid uuid; nm text;
begin
  if me is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'not allowed'; end if;
  if not own and not public.has_badge('critic') then raise exception 'badge_required'; end if;
  body := btrim(coalesce(body, '')); if body = '' then raise exception 'empty'; end if; if length(body) > 12000 then raise exception 'too_long'; end if;
  if fit is not null and (fit < 0 or fit > 100) then raise exception 'bad_score'; end if;
  if s is not null and (jsonb_typeof(s) <> 'object' or length(s::text) > 60000) then s := null; end if;
  select * into m from public.mod_analyze(body, false, null, 0);
  if m.flag = 'csam' or (m.flag = 'red' and m.directed) then raise exception 'flagged'; end if;
  if not own and (select count(*) from public.lyric_edits where user_id = me and created_at > now() - interval '1 day') >= 5 then raise exception 'lyrics_limit'; end if;
  st := case when own or coalesce(fit, 0) >= 40 then 'applied' else 'denied' end;
  insert into public.lyric_edits (track_key, user_id, body, sync, score, parts, status) values (left(k, 200), me, body, s, fit, parts, st) returning id into lid;
  if st = 'applied' and not own then select display_name into nm from public.profiles where id = me;
    perform public.dev_notify('lyrics', 'Lyrics updated', coalesce(nm, 'A listener') || ' changed the lyrics on ' || left(k, 80) || ' (' || fit || '% fit).', lid::text); end if;
  return jsonb_build_object('id', lid, 'status', st, 'score', fit);
end $$;
drop function if exists public.request_lyrics_review(uuid, text);
create function public.request_lyrics_review(lid uuid, msg text) returns void language plpgsql security definer set search_path = public as $$
declare e public.lyric_edits; nm text;
begin
  select * into e from public.lyric_edits where id = lid and user_id = auth.uid() for update; if not found then raise exception 'not_found'; end if;
  if e.status <> 'denied' then raise exception 'not_denied'; end if;
  update public.lyric_edits set status = 'review', why = left(coalesce(msg, ''), 500) where id = lid;
  select display_name into nm from public.profiles where id = e.user_id;
  perform public.dev_notify('lyrics', 'Lyrics to review', coalesce(nm, 'A listener') || ' asks you to review their lyrics for ' || left(e.track_key, 80) || '.', lid::text);
end $$;
drop function if exists public.decide_lyrics(uuid, boolean, text);
create function public.decide_lyrics(lid uuid, ok boolean, msg text) returns void language plpgsql security definer set search_path = public as $$
declare e public.lyric_edits;
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  select * into e from public.lyric_edits where id = lid for update; if not found then raise exception 'not_found'; end if;
  if msg = 'reverted' then update public.lyric_edits set status = 'reverted', decided_at = now() where id = lid; return; end if;
  update public.lyric_edits set status = case when ok then 'approved' else 'declined' end, note = left(coalesce(msg, ''), 300), decided_at = now(), created_at = case when ok then now() else created_at end where id = lid;
  insert into public.user_notifications (user_id, kind, title, body) values (e.user_id, 'system', case when ok then 'Your lyrics were approved' else 'Lyrics review' end, case when ok then 'Your lyrics are live.' else left(coalesce(nullif(msg, ''), 'Not approved this time.'), 300) end);
  update public.dev_notifications set read = true where ref = lid::text;
end $$;

-- ---------- lyric check-ins: listeners confirm or fix the lines they just heard during live lyrics ----------
create table if not exists public.lyric_checks (
  id uuid primary key default gen_random_uuid(), track_key text not null check (length(track_key) between 1 and 200),
  user_id uuid not null default auth.uid() references auth.users on delete cascade, ok boolean not null,
  line_from int not null default 0, line_to int not null default 0, fix text check (length(fix) <= 1200), full_text text check (length(full_text) <= 12000),
  score int check (score between 0 and 100), sync jsonb, snap text check (snap is null or (length(snap) <= 200000 and snap like 'data:image/png;base64,%')),
  status text not null default 'waiting' check (status in ('yes', 'waiting', 'applied', 'approved', 'declined')), created_at timestamptz not null default now()
);
create index if not exists lyric_checks_key on public.lyric_checks (track_key, ok, status, created_at);
alter table public.lyric_checks enable row level security;
drop policy if exists "checks read" on public.lyric_checks; create policy "checks read" on public.lyric_checks for select using (user_id = auth.uid() or public.is_owner());
grant select on public.lyric_checks to authenticated;
create or replace function public.lyric_check(k text, ok boolean, lf int, lt int, fix text, full_text text, fit int, s jsonb, snap text) returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); cid uuid; m record; other public.lyric_checks; nm text; norm text; lid uuid;
begin
  if me is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'not allowed'; end if;
  if (select count(*) from public.lyric_checks where user_id = me and created_at > now() - interval '1 day') >= 20 then raise exception 'check_limit'; end if;
  if fit is not null and (fit < 0 or fit > 100) then raise exception 'bad_score'; end if;
  if snap is not null and (length(snap) > 200000 or snap not like 'data:image/png;base64,%') then snap := null; end if;
  if s is not null and (jsonb_typeof(s) <> 'object' or length(s::text) > 60000) then s := null; end if;
  if ok then insert into public.lyric_checks (track_key, user_id, ok, line_from, line_to, snap, status) values (left(k, 200), me, true, greatest(lf, 0), greatest(lt, 0), snap, 'yes'); return jsonb_build_object('status', 'yes'); end if;
  fix := btrim(coalesce(fix, '')); full_text := btrim(coalesce(full_text, '')); if fix = '' or full_text = '' then raise exception 'empty'; end if;
  select * into m from public.mod_analyze(fix, false, null, 0); if m.flag = 'csam' or (m.flag = 'red' and m.directed) then raise exception 'flagged'; end if;
  insert into public.lyric_checks (track_key, user_id, ok, line_from, line_to, fix, full_text, score, sync, snap) values (left(k, 200), me, false, greatest(lf, 0), greatest(lt, 0), left(fix, 1200), left(full_text, 12000), fit, s, snap) returning id into cid;
  norm := regexp_replace(lower(fix), '[^a-z0-9'' \n]', '', 'g'); norm := regexp_replace(regexp_replace(norm, '[ \t]+', ' ', 'g'), '\n+', E'\n', 'g');
  select * into other from public.lyric_checks c where c.track_key = left(k, 200) and not c.ok and c.status = 'waiting' and c.user_id <> me
    and regexp_replace(regexp_replace(regexp_replace(lower(c.fix), '[^a-z0-9'' \n]', '', 'g'), '[ \t]+', ' ', 'g'), '\n+', E'\n', 'g') = norm order by c.created_at limit 1;
  select display_name into nm from public.profiles where id = me;
  if coalesce(fit, 0) >= 40 and (public.is_owner() or public.has_badge('critic') or other.id is not null) then
    insert into public.lyric_edits (track_key, user_id, body, sync, score, status, note) values (left(k, 200), coalesce(other.user_id, me), left(full_text, 12000), s, fit, 'applied', case when other.id is not null then 'Confirmed by 2 listeners' else 'Fixed during live lyrics' end) returning id into lid;
    update public.lyric_checks set status = 'applied' where id in (cid, other.id);
    perform public.dev_notify('lyrics', 'Lyrics fixed by listeners', coalesce(nm, 'A listener') || ' fixed lines in ' || left(k, 80) || ' (' || fit || '% fit).', lid::text);
    return jsonb_build_object('status', 'applied', 'confirmed', other.id is not null);
  end if;
  perform public.dev_notify('lyrics', 'Lyric fix waiting', coalesce(nm, 'A listener') || ' suggested a fix for ' || left(k, 80) || '.', cid::text);
  return jsonb_build_object('status', 'waiting');
end $$;
-- how right listeners say a song's lyrics are (last 180 days); counts only, nobody's answers
create or replace function public.lyric_accuracy(k text) returns table (checks int, yes int) language sql stable security definer set search_path = public as $$
  select count(*)::int, count(*) filter (where ok)::int from public.lyric_checks where track_key = k and created_at > now() - interval '180 days'
$$;
create or replace function public.decide_fix(cid uuid, ok boolean) returns void language plpgsql security definer set search_path = public as $$
declare c public.lyric_checks;
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  select * into c from public.lyric_checks where id = cid and not lyric_checks.ok for update; if not found then raise exception 'not_found'; end if;
  update public.lyric_checks set status = case when decide_fix.ok then 'approved' else 'declined' end where id = cid;
  if decide_fix.ok then insert into public.lyric_edits (track_key, user_id, body, sync, score, status, note) values (c.track_key, c.user_id, c.full_text, c.sync, c.score, 'approved', 'Listener fix approved'); end if;
  insert into public.user_notifications (user_id, kind, title, body) values (c.user_id, 'system', case when decide_fix.ok then 'Your lyric fix is live' else 'Lyric fix' end, case when decide_fix.ok then 'Your fix was approved.' else 'Not approved this time.' end);
  update public.dev_notifications set read = true where ref = cid::text;
end $$;

-- ---------- cloud space: 100 MB × the badge storage boost, +635 GB with Storage+ ----------
create or replace function public.is_owner_id(uid uuid) returns boolean language sql stable security definer set search_path = public as $$ select exists (select 1 from public.owners where user_id = uid) $$;
create or replace function public.cloud_quota(uid uuid) returns bigint language sql stable security definer set search_path = public as $$
  select (100000000 * public.storage_boost(uid))::bigint + case when public.is_owner_id(uid) or coalesce((select storage_plus_until from public.profiles where id = uid), '-infinity') > now() then 635000000000 else 0 end
$$;
create or replace function public.cloud_used() returns bigint language plpgsql stable security definer set search_path = public as $$
begin
  if to_regclass('storage.objects') is null or auth.uid() is null then return 0; end if;
  return coalesce((select sum(coalesce((o.metadata->>'size')::bigint, 0)) from storage.objects o where o.bucket_id = 'themes' and split_part(o.name, '/', 1) = auth.uid()::text), 0);
end $$;
-- theme songs live in Supabase Storage (bucket "themes"): one folder per listener, WAV only, within their cloud space
do $$ begin
  if to_regclass('storage.objects') is not null and to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('themes', 'themes', true, 262144000, array['audio/wav', 'audio/x-wav', 'audio/wave', 'audio/vnd.wave', 'audio/mpeg', 'audio/mp3'])
      on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists "themes upload own folder" on storage.objects';
    execute $p$create policy "themes upload own folder" on storage.objects for insert to authenticated with check (bucket_id = 'themes' and split_part(name, '/', 1) = auth.uid()::text and (public.is_owner() or coalesce((select iq from public.profiles where id = auth.uid()), 0) >= public.master_at() or public.eff_badge(auth.uid()) = 'vip'))$p$;
    execute 'drop policy if exists "themes list own folder" on storage.objects';
    execute $p$create policy "themes list own folder" on storage.objects for select to authenticated using (bucket_id = 'themes' and split_part(name, '/', 1) = auth.uid()::text)$p$;
    execute 'drop policy if exists "themes delete own folder" on storage.objects';
    execute $p$create policy "themes delete own folder" on storage.objects for delete to authenticated using (bucket_id = 'themes' and split_part(name, '/', 1) = auth.uid()::text)$p$;
  end if;
end $$;
create or replace function public.themes_quota() returns trigger language plpgsql security definer set search_path = public as $$
declare uid uuid; used bigint; sz bigint;
begin
  if new.bucket_id <> 'themes' then return new; end if;
  sz := coalesce((new.metadata->>'size')::bigint, 0); if sz = 0 then return new; end if;
  uid := nullif(split_part(new.name, '/', 1), '')::uuid;
  select coalesce(sum(coalesce((o.metadata->>'size')::bigint, 0)), 0) into used from storage.objects o where o.bucket_id = 'themes' and split_part(o.name, '/', 1) = uid::text and o.id <> new.id;
  if used + sz > public.cloud_quota(uid) then raise exception 'over_quota'; end if;
  return new;
exception when invalid_text_representation then raise exception 'bad_path';
end $$;
do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop trigger if exists themes_quota on storage.objects';
    execute 'create trigger themes_quota before insert or update on storage.objects for each row execute function public.themes_quota()';
  end if;
end $$;

-- internal: only the server's own triggers may call these
revoke execute on function public.mod_analyze(text, boolean, text, int) from public, anon, authenticated;
revoke execute on function public.iq_award(uuid, text, real, text) from public, anon, authenticated;

-- who owns the site: already public (their comments and reviews show the crown); lets every badge show everywhere
create or replace function public.owner_ids() returns setof uuid language sql stable security definer set search_path = public as $$ select user_id from public.owners $$;

-- headphone modes' voicing (3.18): the tuned values the locked build leaves out. Only VIP, Creator (badge or approved)
-- and VIP Creator accounts and the site owner get it; a Master IQ badge alone doesn't count, and signed-out visitors can't call it.
create or replace function public.hp_voicing() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v jsonb := $hp${"match":{"8d":[2.4,2.4,2.4,2.4,2.4],"shd":[0,-0.51,-0.51,-0.7,-1.65],"shdb":[0,1.36,2.93,4.38,5.52],"profile":[0,0,0,0,0]},"e8":{"xover":120,"mono":0.6,"lmF":320,"lmQ":0.6,"lmDb":-2,"hiF":7000,"hiDb":3,"room":0.35},"shd":{"t0":14,"t0b":8,"r0":1,"r0b":3,"a0":0.01,"a0p":0.035,"t1":15,"r1":0.8,"a1":0.008,"a1p":0.02,"t2":10,"t2f":16,"r2":1.5,"r2f":3,"a2":0.0015,"t3":18,"r3":1.2,"a3":0.002,"pres":0.5,"air":6,"room":0.3,"spring":0.28,"sat":0.6},"shdb":{"t0":20,"r0":2,"a0":0.02,"a0p":0.05,"t1":14,"r1":0.5,"a1":0.015,"t2":16,"t2m":8,"r2":1,"r2m":2,"a2":0.002,"t3":14,"t3h":6,"r3":0.3,"r3h":1,"a3":0.003,"tex":4,"texBase":0.3,"sat":0.5}}$hp$::jsonb;
begin
  if public.has_badge('critic') then return v; end if;
  -- 3.22: everyone else (free accounts, and visitors on their 8D trial) gets 8D only. The paid modes' settings stay on the server:
  -- they're sent as neutral zeros, so S-HD and S-HD (B) do nothing without a VIP or Creator badge
  return jsonb_build_object('only', '8d', 'e8', v->'e8',
    'match', jsonb_build_object('8d', v->'match'->'8d', 'shd', '[0,0,0,0,0]'::jsonb, 'shdb', '[0,0,0,0,0]'::jsonb, 'profile', '[0,0,0,0,0]'::jsonb),
    'shd', (select jsonb_object_agg(k, 0) from jsonb_object_keys(v->'shd') k), 'shdb', (select jsonb_object_agg(k, 0) from jsonb_object_keys(v->'shdb') k));
end $$;

insert into public.sk_migrations (version, name) values ('0004', 'creators') on conflict (version) do nothing;
