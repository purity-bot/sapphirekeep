-- ============================================================================
-- migration 0002 · 3.12 · IQ points, badges, critic reviews and lyric thoughts
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- ============================================================================
-- IQ, badges, critic reviews and lyric thoughts
-- ============================================================================
create table if not exists public.iq_rules (kind text primary key, points real not null, max_points real, daily_cap int not null default 0);
create table if not exists public.iq_events (id bigserial primary key, user_id uuid not null references auth.users on delete cascade, kind text not null, points real not null, ref text, created_at timestamptz not null default now());
create index if not exists iq_events_user on public.iq_events (user_id, kind, created_at);
create index if not exists iq_events_ref on public.iq_events (user_id, kind, ref);

create or replace function public.master_at() returns numeric language sql stable security definer set search_path = public as
$$ select coalesce((select points from public.iq_rules where kind = 'master_at'), 1000000)::numeric $$;

create or replace function public.iq_pts(k text, len int) returns real language sql stable security definer set search_path = public as $$
  select case
    when k = 'comment' then least(coalesce(max_points, points), points + floor(len / 60.0) * 0.1)
    when k = 'review' then least(coalesce(max_points, points), points + floor(len / 250.0) * 0.6)
    else points end::real
  from public.iq_rules where kind = k
$$;

-- the badge that counts right now: the site owner has everything; then VIP Creator while paid up, then an approved Creator, then a paid VIP
create or replace function public.eff_badge(uid uuid) returns text language sql stable security definer set search_path = public as $$
  select case when exists (select 1 from public.owners o where o.user_id = uid) then 'vip' else coalesce((select case when p.badge = 'vip' and (p.badge_until is null or p.badge_until > now()) then 'vip'
    when p.creator then 'creator'
    when p.badge in ('critic', 'creator') and (p.badge_until is null or p.badge_until > now()) then p.badge else 'none' end from public.profiles p where p.id = uid), 'none') end
$$;
create or replace function public.badge_rank(b text) returns int language sql immutable as $$ select case b when 'vip' then 3 when 'creator' then 2 when 'critic' then 1 else 0 end $$;
-- storage: each badge tier adds 25%, a Master adds 250% more
create or replace function public.storage_boost(uid uuid) returns real language sql stable security definer set search_path = public as $$
  select (1 + 0.25 * public.badge_rank(public.eff_badge(uid)) + case when coalesce((select iq from public.profiles where id = uid), 1) >= public.master_at() then 2.5 else 0 end)::real
$$;

-- the only way IQ changes (besides the owner): daily caps, once-per-thing, badge bonus, 7-day streak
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

create or replace function public.has_badge(need text) returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and public.badge_rank(public.eff_badge(auth.uid())) >= public.badge_rank(need)
$$;

-- points for comments, replies, conversations and milestones
create or replace function public.comments_iq() returns trigger language plpgsql security definer set search_path = public as $$
declare par record; n int; reps int;
begin
  if new.flag <> 'green' or new.hidden then return new; end if;
  if new.parent_id is null then
    perform public.iq_award(new.user_id, 'comment', public.iq_pts('comment', char_length(new.body)), 'c:' || new.id);
  else
    perform public.iq_award(new.user_id, 'reply', public.iq_pts('reply', 0), 'c:' || new.id);
    select * into par from public.comments where id = new.parent_id;
    if par.user_id <> new.user_id then
      perform public.iq_award(par.user_id, 'replied', public.iq_pts('replied', 0), 'c:' || new.id);
      if new.by_owner then perform public.iq_award(par.user_id, 'artist_reply', public.iq_pts('artist_reply', 0), 'c:' || new.id); end if;
    end if;
    select count(distinct user_id) into reps from public.comments where parent_id = new.parent_id and user_id <> par.user_id and flag = 'green' and not hidden;
    if reps >= 3 and par.flag = 'green' and not par.hidden then perform public.iq_award(par.user_id, 'warm_thread', public.iq_pts('warm_thread', 0), 't:' || par.id); end if;
  end if;
  select count(*) into n from public.comments where user_id = new.user_id and flag = 'green' and not hidden;
  if n >= 1 then perform public.iq_award(new.user_id, 'first_comment', public.iq_pts('first_comment', 0), 'm:1'); end if;
  if n >= 10 then perform public.iq_award(new.user_id, 'comments_10', public.iq_pts('comments_10', 0), 'm:10'); end if;
  if n >= 100 then perform public.iq_award(new.user_id, 'comments_100', public.iq_pts('comments_100', 0), 'm:100'); end if;
  return new;
end $$;
drop trigger if exists comments_iq on public.comments;
create trigger comments_iq after insert on public.comments for each row execute function public.comments_iq();

create or replace function public.ratings_iq() returns trigger language plpgsql security definer set search_path = public as $$
begin perform public.iq_award(new.user_id, 'rate', public.iq_pts('rate', 0), 'r:' || new.track_key); return new; end $$;
drop trigger if exists ratings_iq on public.ratings;
create trigger ratings_iq after insert on public.ratings for each row execute function public.ratings_iq();

-- called by the player when someone listens to a whole song
create or replace function public.iq_listen(tk text) returns real language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.can_post() or tk is null or char_length(tk) > 200 then return 0; end if;
  return public.iq_award(auth.uid(), 'listen', public.iq_pts('listen', 0), 'l:' || tk || ':' || (now() at time zone 'utc')::date);
end $$;

-- critic reviews: one per song per person, for VIP and Creator badges
create table if not exists public.reviews (
  id uuid primary key default gen_random_uuid(),
  track_key text not null check (char_length(track_key) between 1 and 200),
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  display_name text not null default '',
  title text not null default '' check (char_length(title) <= 120),
  body text not null check (char_length(body) between 1 and 5200),
  score int not null check (score between 0 and 5),
  flag text not null default 'green', action text not null default 'none', why text, words text[],
  hidden boolean not null default false, created_at timestamptz not null default now(),
  unique (user_id, track_key)
);
create or replace function public.reviews_check() returns trigger language plpgsql security definer set search_path = public as $$
declare r record; l record;
begin
  if new.user_id is distinct from auth.uid() then raise exception 'not allowed'; end if;
  perform public.mod_gate(new.user_id);
  if not public.has_badge('critic') then raise exception 'badge_required' using hint = 'Reviews are for VIP and Creator badges.'; end if;
  new.id := gen_random_uuid(); new.created_at := now();
  new.display_name := coalesce((select display_name from public.profiles where id = new.user_id), 'Listener');
  select * into r from public.mod_analyze(new.title || '. ' || new.body, false, null, 0);
  new.flag := r.flag; new.why := r.why; new.words := r.words;
  select * into l from public.mod_ladder(new.user_id, r.flag, r.why, r.words, new.body, new.id);
  new.action := l.act; new.hidden := l.hide;
  return new;
end $$;
drop trigger if exists reviews_check on public.reviews;
create trigger reviews_check before insert on public.reviews for each row execute function public.reviews_check();
create or replace function public.reviews_iq() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.flag = 'green' and not new.hidden and char_length(new.body) >= 200 then
    perform public.iq_award(new.user_id, 'review', public.iq_pts('review', char_length(new.body)), 'v:' || new.track_key);
  end if; return new;
end $$;
drop trigger if exists reviews_iq on public.reviews;
create trigger reviews_iq after insert on public.reviews for each row execute function public.reviews_iq();

-- thoughts on lyrics: Creator badge, up to 2 per song per person
create table if not exists public.lyric_notes (
  id uuid primary key default gen_random_uuid(),
  track_key text not null check (char_length(track_key) between 1 and 200),
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  display_name text not null default '',
  line int not null check (line between 0 and 2000),
  w0 int not null default 0 check (w0 >= 0), w1 int not null default 0 check (w1 >= w0 and w1 - w0 <= 80),
  t real check (t is null or (t >= 0 and t < 86400)),
  body text not null check (char_length(body) between 1 and 600),
  flag text not null default 'green', action text not null default 'none', why text, words text[],
  hidden boolean not null default false, created_at timestamptz not null default now()
);
create index if not exists lyric_notes_track on public.lyric_notes (track_key);
create or replace function public.lyric_notes_check() returns trigger language plpgsql security definer set search_path = public as $$
declare r record; l record;
begin
  if new.user_id is distinct from auth.uid() then raise exception 'not allowed'; end if;
  perform public.mod_gate(new.user_id);
  if not public.has_badge('creator') then raise exception 'badge_required' using hint = 'Lyric thoughts are for the Creator badge.'; end if;
  perform pg_advisory_xact_lock(hashtext(new.user_id::text || new.track_key));
  if (select count(*) from public.lyric_notes where user_id = new.user_id and track_key = new.track_key) >= 2 then raise exception 'note_limit' using hint = 'You can leave up to 2 thoughts per song.'; end if;
  new.id := gen_random_uuid(); new.created_at := now();
  new.display_name := coalesce((select display_name from public.profiles where id = new.user_id), 'Listener');
  select * into r from public.mod_analyze(new.body, false, null, 0);
  new.flag := r.flag; new.why := r.why; new.words := r.words;
  select * into l from public.mod_ladder(new.user_id, r.flag, r.why, r.words, new.body, new.id);
  new.action := l.act; new.hidden := l.hide;
  return new;
end $$;
drop trigger if exists lyric_notes_check on public.lyric_notes;
create trigger lyric_notes_check before insert on public.lyric_notes for each row execute function public.lyric_notes_check();
create or replace function public.lyric_notes_iq() returns trigger language plpgsql security definer set search_path = public as $$
begin if new.flag = 'green' and not new.hidden then perform public.iq_award(new.user_id, 'lyric_note', public.iq_pts('lyric_note', 0), 'n:' || new.id); end if; return new; end $$;
drop trigger if exists lyric_notes_iq on public.lyric_notes;
create trigger lyric_notes_iq after insert on public.lyric_notes for each row execute function public.lyric_notes_iq();

-- owner tools
create or replace function public.grant_badge(uid uuid, b text, until timestamptz) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  if b not in ('none', 'critic', 'creator', 'vip') then raise exception 'bad_badge'; end if;
  insert into public.profiles (id, display_name) values (uid, 'Listener') on conflict (id) do nothing;
  if b = 'creator' then update public.profiles set creator = true where id = uid;
  elsif b = 'none' then update public.profiles set badge = 'none', badge_until = null, creator = false where id = uid;
  else update public.profiles set badge = b, badge_until = until where id = uid; end if;
  insert into public.moderation_log (user_id, action, why) values (uid, 'badge', case when b = 'none' then 'Badge removed' else b || ' badge until ' || coalesce(to_char(until, 'YYYY-MM-DD'), 'always') end);
end $$;
create or replace function public.iq_adjust(uid uuid, pts real, why text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  insert into public.profiles (id, display_name) values (uid, 'Listener') on conflict (id) do nothing;
  insert into public.iq_events (user_id, kind, points, ref) values (uid, 'owner', round(pts::numeric, 1), left(why, 120));
  update public.profiles set iq = greatest(1, iq + round(pts::numeric, 1)) where id = uid;
end $$;

insert into public.sk_migrations (version, name) values ('0002', 'iq_badges') on conflict (version) do nothing;
