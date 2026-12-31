-- ============================================================================
-- migration 0005 · 3.19 · skip map, lyric help, listening parties, stems
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- =====================================================================================================
-- 3.19: skip map, lyric help, listening parties, stems
-- =====================================================================================================

-- ---------- listens and skips: the Creator skip map and the skip stats everyone can see ----------
create table if not exists public.listens (
  id bigserial primary key,
  track_key text not null check (char_length(track_key) between 1 and 200),
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  genre text check (genre is null or char_length(genre) <= 60),
  dur real not null check (dur > 0 and dur < 7200),
  at_s real not null check (at_s >= 0 and at_s < 7200),
  skipped boolean not null,
  created_at timestamptz not null default now()
);
create index if not exists listens_track on public.listens (track_key, created_at desc);
create index if not exists listens_user on public.listens (user_id, created_at desc);
alter table public.listens enable row level security;   -- no one reads raw listens; only the summaries below
alter table public.profiles add column if not exists show_skips boolean not null default false;   -- appear by name in skip stats (opt-in)
create table if not exists public.skip_map_uses (id bigserial primary key, user_id uuid not null default auth.uid() references auth.users on delete cascade, track_key text not null, created_at timestamptz not null default now());
create index if not exists skip_map_uses_user on public.skip_map_uses (user_id, created_at desc);
alter table public.skip_map_uses enable row level security;
drop policy if exists "own skip map uses" on public.skip_map_uses;
create policy "own skip map uses" on public.skip_map_uses for select using (user_id = auth.uid());

-- a listen ends (finished or skipped): one per person per song per 30 seconds
create or replace function public.record_listen(tk text, g text, d real, pos real) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.can_post() then return false; end if;
  if tk is null or char_length(tk) > 200 or d is null or d <= 0 or d >= 7200 or pos is null or pos < 0 then return false; end if;
  pos := least(pos, d);
  if exists (select 1 from public.listens where user_id = auth.uid() and track_key = tk and created_at > now() - interval '30 seconds') then return false; end if;
  insert into public.listens (track_key, user_id, genre, dur, at_s, skipped) values (tk, auth.uid(), nullif(left(trim(coalesce(g, '')), 60), ''), d, pos, pos < d * 0.9 and d - pos > 10);
  return true;
end $$;

-- how good a community member someone is, 0–100: IQ, friendly comments, reviews and time here, minus warnings and pauses
create or replace function public.community_score(uid uuid) returns int language sql stable security definer set search_path = public as $$
  select greatest(0, least(100, round(
      least(30, 6 * ln(1 + coalesce(p.iq, 1)::float))
    + least(25, (select count(*) from public.comments c where c.user_id = uid and c.flag = 'green' and not c.hidden) * 0.5)
    + least(25, (select count(*) from public.reviews r where r.user_id = uid) * 5)
    + least(10, extract(epoch from now() - p.created_at) / 86400 / 9)
    + 10 - least(40, coalesce((select s.yellows * 2 + s.warnings * 5 + s.timeouts * 10 + case when s.banned or s.suspended then 40 else 0 end from public.user_status s where s.user_id = uid), 0))
  )))::int from public.profiles p where p.id = uid
$$;

-- what everyone sees about the people who skip a song: totals always; averages only with 3+ skippers; names only for people who opted in
create or replace function public.skip_stats(tk text) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r jsonb; nsk int;
begin
  select count(distinct user_id) into nsk from public.listens where track_key = tk and skipped and created_at > now() - interval '180 days';
  with l as (select * from public.listens where track_key = tk and created_at > now() - interval '180 days'),
  sk as (select distinct user_id from l where skipped),
  g as (select x.genre, count(*) n from public.listens x where x.user_id in (select user_id from sk) and x.skipped and x.genre is not null group by x.genre order by n desc limit 5),
  rg as (select x.genre, round(avg(rt.stars)::numeric, 1) stars from public.ratings rt join (select distinct user_id, track_key, genre from public.listens where genre is not null) x on x.user_id = rt.user_id and x.track_key = rt.track_key
         where rt.user_id in (select user_id from sk) and x.genre in (select genre from g) group by x.genre)
  select jsonb_build_object(
    'listens', (select count(*) from l), 'skips', (select count(*) from l where skipped), 'listeners', (select count(distinct user_id) from l), 'skippers', nsk,
    'skip_rate', (select case when count(*) = 0 then 0 else round(100.0 * count(*) filter (where skipped) / count(*)) end from l),
    'avg_at', (select round(avg(100.0 * at_s / dur)) from l where skipped),
    'genres', case when nsk >= 3 then coalesce((select jsonb_agg(jsonb_build_object('genre', g.genre, 'skips', g.n, 'stars', rg.stars) order by g.n desc) from g left join rg using (genre)), '[]'::jsonb) else '[]'::jsonb end,
    'avg_iq', case when nsk >= 3 then (select round(avg(p.iq)) from public.profiles p where p.id in (select user_id from sk)) end,
    'avg_community', case when nsk >= 3 then (select round(avg(public.community_score(user_id))) from sk) end,
    'named', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.display_name, 'iq', p.iq, 'community', public.community_score(p.id), 'badge', public.eff_badge(p.id),
        'skips', (select count(*) from l where l.user_id = p.id and l.skipped),
        'genre', (select x.genre from public.listens x where x.user_id = p.id and x.skipped and x.genre is not null group by x.genre order by count(*) desc limit 1)) order by p.iq desc)
      from (select p.* from public.profiles p where p.id in (select user_id from sk) and p.show_skips order by p.iq desc limit 12) p), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- the skip map (Creators and up): where in the song people leave. Uses 1–2 are 25 minutes apart, 3–6 are 125 minutes apart, 6 in any 24 hours (the artist and Devs: unlimited).
-- 3.20: a rolling 24-hour window, so the limits don't reset at midnight UTC (a look at 23:59 and another at 00:00 used to pass)
create or replace function public.skip_map_left() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid(); n int; last timestamptz; first timestamptz; nxt timestamptz;
begin
  if me is null then return null; end if;
  if public.is_owner() then return jsonb_build_object('unlimited', true); end if;
  select count(*), min(created_at) into n, first from public.skip_map_uses where user_id = me and created_at > now() - interval '24 hours';
  select max(created_at) into last from public.skip_map_uses where user_id = me;
  nxt := case when n >= 6 then first + interval '24 hours' when last is null then now() else greatest(now(), last + case when n <= 1 then interval '25 minutes' else interval '125 minutes' end) end;
  return jsonb_build_object('used', n, 'left', greatest(0, 6 - n), 'next_at', nxt, 'gap_min', case when n <= 1 then 25 else 125 end);
end $$;
create or replace function public.skip_map(tk text) returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); n int; last timestamptz; first timestamptz; gap interval; tot int;
begin
  if me is null then raise exception 'signin'; end if;
  if not public.has_badge('creator') then raise exception 'badge_required' using hint = 'The skip map is for Creators and VIP Creators.'; end if;
  if not public.can_post() then raise exception 'blocked'; end if;
  if tk is null or char_length(tk) > 200 then raise exception 'bad_track'; end if;
  if not public.is_owner() then
    perform pg_advisory_xact_lock(hashtext('skipmap:' || me::text));
    select count(*), min(created_at) into n, first from public.skip_map_uses where user_id = me and created_at > now() - interval '24 hours';
    select max(created_at) into last from public.skip_map_uses where user_id = me;
    if n >= 6 then raise exception 'skipmap_daily' using hint = to_char((first + interval '24 hours') at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'); end if;
    gap := case when n <= 1 then interval '25 minutes' else interval '125 minutes' end;
    if last is not null and last + gap > now() then raise exception 'skipmap_wait' using hint = to_char((last + gap) at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'); end if;
    insert into public.skip_map_uses (user_id, track_key) values (me, tk);
  end if;
  select count(*) into tot from public.listens where track_key = tk;
  return jsonb_build_object(
    'listens', tot, 'skips', (select count(*) from public.listens where track_key = tk and skipped),
    'left_at', (select jsonb_agg(coalesce(q.c, 0) order by b) from generate_series(0, 19) b left join (select least(19, floor(at_s / dur * 20))::int k, count(*) c from public.listens where track_key = tk and skipped group by 1) q on q.k = b),
    'still', (select jsonb_agg((select count(*) from public.listens where track_key = tk and at_s / dur >= b / 20.0) order by b) from generate_series(0, 19) b),
    'quota', public.skip_map_left());
end $$;

-- ---------- lyric help: a separate channel for lines Sapphire couldn't make out (not thoughts) ----------
create table if not exists public.lyric_help_open (
  track_key text not null check (char_length(track_key) between 1 and 200), line int not null check (line between 0 and 2000),
  text_now text not null default '' check (char_length(text_now) <= 300), reason text not null default '' check (char_length(reason) <= 120),
  explicit boolean not null default false, open boolean not null default true, created_at timestamptz not null default now(), primary key (track_key, line)
);
create table if not exists public.lyric_help (
  id bigserial primary key, track_key text not null, line int not null, user_id uuid not null default auth.uid() references auth.users on delete cascade,
  heard text not null check (char_length(heard) between 1 and 200), norm text not null,
  status text not null default 'pending' check (status in ('pending', 'accepted', 'declined', 'spam')), created_at timestamptz not null default now(), unique (track_key, line, user_id)
);
alter table public.lyric_help_open enable row level security; alter table public.lyric_help enable row level security;
drop policy if exists "anyone sees open lines" on public.lyric_help_open; create policy "anyone sees open lines" on public.lyric_help_open for select using (true);
drop policy if exists "owner opens lines" on public.lyric_help_open; create policy "owner opens lines" on public.lyric_help_open for all using (public.is_owner()) with check (public.is_owner());
drop policy if exists "own suggestions" on public.lyric_help; create policy "own suggestions" on public.lyric_help for select using (user_id = auth.uid() or public.is_owner());

-- what's open on a song, and how many have helped (never what they wrote: no pile-ons, nothing for trolls to see)
create or replace function public.lyric_help_lines(tk text) returns table (line int, text_now text, reason text, explicit boolean, helpers int, mine text) language sql stable security definer set search_path = public as $$
  select o.line, o.text_now, o.reason, o.explicit, (select count(*)::int from public.lyric_help h where h.track_key = o.track_key and h.line = o.line and h.status <> 'spam'),
         (select h.heard from public.lyric_help h where h.track_key = o.track_key and h.line = o.line and h.user_id = auth.uid())
  from public.lyric_help_open o where o.track_key = tk and o.open order by o.line
$$;
create or replace function public.suggest_lyric(tk text, ln int, txt text) returns text language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); o record; p record; r record; nrm text; letters int; caps int; today int;
begin
  if me is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'blocked'; end if;
  select * into o from public.lyric_help_open where track_key = tk and line = ln and open; if not found then raise exception 'line_closed'; end if;
  select * into p from public.profiles where id = me;
  if p.created_at > now() - interval '2 days' then raise exception 'too_new' using hint = 'Lyric help opens two days after you join.'; end if;
  if not exists (select 1 from public.listens l where l.user_id = me and l.track_key = tk and l.at_s >= 30)
     and not exists (select 1 from public.iq_events e where e.user_id = me and e.ref like 'l:' || tk || ':%') then raise exception 'listen_first' using hint = 'Listen to the song first.'; end if;
  select count(*) into today from public.lyric_help where user_id = me and created_at > now() - interval '1 day';
  if today >= 12 then raise exception 'help_limit' using hint = 'Up to 12 lyric suggestions a day.'; end if;
  txt := regexp_replace(trim(coalesce(txt, '')), '\s+', ' ', 'g');
  if char_length(txt) < 1 or char_length(txt) > 200 then raise exception 'bad_length'; end if;
  /* spam shapes: links, handles, repeated letters, shouting, number strings, nothing but symbols */
  if txt ~* '(https?://|www\.|\.(com|net|org|io|gg|ly|me|tv)\b|@\w)' then raise exception 'no_links'; end if;
  if txt ~ '(.)\1{4,}' or txt !~ '[[:alpha:]]' or char_length(regexp_replace(txt, '[0-9]', '', 'g')) < char_length(txt) * 0.7 then raise exception 'looks_like_spam'; end if;
  letters := char_length(regexp_replace(txt, '[^[:alpha:]]', '', 'g')); caps := char_length(regexp_replace(txt, '[^[:upper:]]', '', 'g'));
  if letters > 8 and caps > letters * 0.8 then raise exception 'looks_like_spam'; end if;
  if o.text_now <> '' and (char_length(txt) < greatest(2, char_length(o.text_now) * 0.4) or char_length(txt) > char_length(o.text_now) * 2.5 + 12) then raise exception 'not_the_line' using hint = 'Write just what you hear in this line.'; end if;
  /* trolling, bullying and dark content: the comment analyzer must pass it (lines the artist marked explicit may swear, but never threaten or target anyone) */
  select * into r from public.mod_analyze(txt, false, null, 0);
  if r.flag <> 'green' and not (o.explicit and r.flag = 'yellow' and not r.directed) then raise exception 'flagged'; end if;
  nrm := lower(regexp_replace(txt, '[^[:alnum:]'' ]', '', 'g'));
  /* a raid: the same words from five accounts under a week old within 10 minutes are held back */
  if (select count(*) from public.lyric_help h join public.profiles q on q.id = h.user_id where h.track_key = tk and h.line = ln and h.norm = nrm and h.created_at > now() - interval '10 minutes' and q.created_at > now() - interval '7 days') >= 4
    then raise exception 'held' using hint = 'Too many identical suggestions from new accounts. Try again later.'; end if;
  insert into public.lyric_help (track_key, line, user_id, heard, norm) values (tk, ln, me, txt, nrm)
    on conflict (track_key, line, user_id) do update set heard = excluded.heard, norm = excluded.norm, created_at = now() where public.lyric_help.status = 'pending';
  return 'pending';
end $$;
-- for the artist: suggestions grouped by what they say, most agreed first
create or replace function public.lyric_help_review(tk text) returns table (line int, norm text, heard text, votes int, newest timestamptz) language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  return query select h.line, h.norm, (array_agg(h.heard order by h.created_at))[1], count(*)::int, max(h.created_at) from public.lyric_help h
    where h.track_key = tk and h.status = 'pending' group by h.line, h.norm order by h.line, count(*) desc;
end $$;
create or replace function public.decide_lyric_help(tk text, ln int, nrm text, verdict text) returns int language plpgsql security definer set search_path = public as $$
declare n int := 0; u record;
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  if verdict not in ('accept', 'decline', 'spam') then raise exception 'bad_verdict'; end if;
  if verdict = 'accept' then
    for u in select user_id from public.lyric_help where track_key = tk and line = ln and norm = nrm and status = 'pending' loop
      perform public.iq_award(u.user_id, 'lyric_help', public.iq_pts('lyric_help', 0), 'lh:' || tk || ':' || ln); n := n + 1;
      insert into public.user_notifications (user_id, kind, title, body, link) values (u.user_id, 'system', 'The artist used your lyric help', 'Thank you for helping with a line Sapphire couldn’t make out.', null);
    end loop;
    update public.lyric_help set status = 'accepted' where track_key = tk and line = ln and norm = nrm and status = 'pending';
    update public.lyric_help set status = 'declined' where track_key = tk and line = ln and status = 'pending';
    update public.lyric_help_open set open = false where track_key = tk and line = ln;
  elsif verdict = 'spam' then
    for u in select user_id from public.lyric_help where track_key = tk and line = ln and norm = nrm and status = 'pending' loop
      insert into public.user_status (user_id, yellows) values (u.user_id, 1) on conflict (user_id) do update set yellows = public.user_status.yellows + 1, updated_at = now();
      insert into public.moderation_log (user_id, flag, action, why, body) values (u.user_id, 'yellow', 'lyric_spam', 'Lyric help marked as spam by the artist', left(nrm, 600)); n := n + 1;
    end loop;
    update public.lyric_help set status = 'spam' where track_key = tk and line = ln and norm = nrm and status = 'pending';
  else
    update public.lyric_help set status = 'declined' where track_key = tk and line = ln and norm = nrm and status = 'pending'; get diagnostics n = row_count;
  end if;
  return n;
end $$;

-- ---------- listening parties ----------
create table if not exists public.parties (
  id uuid primary key default gen_random_uuid(), host uuid not null default auth.uid() references auth.users on delete cascade,
  title text not null check (char_length(title) between 1 and 80), release_id text not null check (char_length(release_id) between 1 and 120),
  release_title text not null default '' check (char_length(release_title) <= 160), starts_at timestamptz not null, mvp boolean not null default false,
  status text not null default 'scheduled' check (status in ('scheduled', 'live', 'ended', 'cancelled')), summary text not null default '',
  created_at timestamptz not null default now(), ended_at timestamptz
);
create index if not exists parties_host on public.parties (host, created_at desc);
alter table public.parties enable row level security;
drop policy if exists "anyone sees parties" on public.parties; create policy "anyone sees parties" on public.parties for select using (status <> 'cancelled' or host = auth.uid());

-- who is this host? a short automatic description from what they actually do here
create or replace function public.party_profile(uid uuid) returns text language plpgsql stable security definer set search_path = public as $$
declare rv int; cm int; ln int; lsn int; pg boolean; bits text[] := '{}';
begin
  select count(*) into rv from public.reviews where user_id = uid;
  select count(*) into cm from public.comments where user_id = uid and flag = 'green' and not hidden;
  select count(*) into ln from public.lyric_notes where user_id = uid;
  select count(*) into lsn from public.listens where user_id = uid and created_at > now() - interval '90 days';
  select coalesce((select public from public.creator_pages where user_id = uid), false) or coalesce((select creator from public.profiles where id = uid), false) into pg;
  if pg then bits := bits || 'makes content (a Creator page)'::text; end if;
  if rv >= 3 then bits := bits || format('reviews music (%s reviews)', rv); elsif rv > 0 then bits := bits || format('has written %s review%s', rv, case when rv = 1 then '' else 's' end); end if;
  if lsn >= 50 then bits := bits || format('listens a lot (%s plays in 90 days)', lsn); elsif lsn >= 10 then bits := bits || format('listens regularly (%s plays in 90 days)', lsn); end if;
  if cm >= 10 or ln >= 3 then bits := bits || format('joins the conversation (%s comments, %s lyric thoughts)', cm, ln); end if;
  if array_length(bits, 1) is null then return 'New here: not much music activity on sapphirekeep yet.'; end if;
  return initcap(left(array_to_string(bits, ', '), 1)) || substr(array_to_string(bits, ', '), 2) || '.';
end $$;
create or replace function public.party_limits(uid uuid) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare b text := public.eff_badge(uid); m0 timestamptz := date_trunc('month', now() at time zone 'utc') at time zone 'utc'; used int; cap int; per text; mvp_used boolean;
begin
  if exists (select 1 from public.owners where user_id = uid) then return jsonb_build_object('unlimited', true, 'mvp', true); end if;
  if b = 'critic' then cap := 4; per := 'month'; select count(*) into used from public.parties where host = uid and status <> 'cancelled' and created_at >= m0;
  elsif b = 'creator' then cap := 6; per := '2 weeks'; select count(*) into used from public.parties where host = uid and status <> 'cancelled' and created_at > now() - interval '14 days';
  elsif b = 'vip' then cap := 8; per := 'month'; select count(*) into used from public.parties where host = uid and status <> 'cancelled' and created_at >= m0;
  else return jsonb_build_object('cap', 0); end if;
  select exists (select 1 from public.parties where host = uid and mvp and created_at >= m0) into mvp_used;
  return jsonb_build_object('cap', cap, 'per', per, 'used', used, 'left', greatest(0, cap - used), 'mvp', b = 'vip' and not mvp_used, 'mvp_used', mvp_used);
end $$;
create or replace function public.host_party(ttl text, rid text, rtitle text, at timestamptz, want_mvp boolean) returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); L jsonb; pid uuid; nm text; summ text; n int;
begin
  if me is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'blocked'; end if;
  perform pg_advisory_xact_lock(hashtext('party:' || me::text));
  L := public.party_limits(me);
  if coalesce((L->>'cap')::int, 1) = 0 and not coalesce((L->>'unlimited')::boolean, false) then raise exception 'badge_required' using hint = 'Listening parties are hosted by VIP members, Creators and VIP Creators.'; end if;
  if not coalesce((L->>'unlimited')::boolean, false) and (L->>'left')::int <= 0 then
    raise exception 'party_limit' using hint = case public.eff_badge(me) when 'critic' then 'VIP members can host 4 listening parties a month.' when 'creator' then 'Creators can host 6 listening parties every two weeks.' else 'VIP Creators can host 8 listening parties a month.' end; end if;
  if want_mvp and not coalesce((L->>'mvp')::boolean, false) then raise exception 'mvp_unavailable' using hint = 'VIP Creators can make one listening party a month their MVP host party.'; end if;
  ttl := left(trim(coalesce(ttl, '')), 80); rtitle := left(trim(coalesce(rtitle, '')), 160);
  if ttl = '' or rid is null or char_length(rid) > 120 then raise exception 'bad_party'; end if;
  if at is null or at < now() - interval '5 minutes' or at > now() + interval '30 days' then raise exception 'bad_time' using hint = 'Pick a time in the next 30 days.'; end if;
  if (select flag from public.mod_analyze(ttl, false, null, 0)) <> 'green' then raise exception 'flagged'; end if;
  select display_name into nm from public.profiles where id = me;
  summ := format('%s hosts “%s”, a listening party for %s. %s', coalesce(nm, 'A listener'), ttl, coalesce(nullif(rtitle, ''), 'a release'), public.party_profile(me));
  insert into public.parties (host, title, release_id, release_title, starts_at, mvp, summary) values (me, ttl, rid, rtitle, at, coalesce(want_mvp, false), summ) returning id into pid;
  if want_mvp then
    /* MVP host: everyone who follows the host, and the host's friends (people who follow each other) */
    insert into public.user_notifications (user_id, from_user, kind, title, body, link)
    select x.id, me, 'party', left(format('%s: listening party %s', coalesce(nm, 'A listener'), case when at <= now() + interval '2 minutes' then 'now' else to_char(at at time zone 'utc', 'Mon DD, HH24:MI "UTC"') end), 120), left(summ, 500), '#/party/' || pid
    from (select f.follower id from public.follows f where f.followee = me union select g.followee from public.follows g where g.follower = me and exists (select 1 from public.follows h where h.follower = g.followee and h.followee = me)) x;
    get diagnostics n = row_count;
  end if;
  return pid;
end $$;
create or replace function public.party_set(pid uuid, st text) returns void language plpgsql security definer set search_path = public as $$
begin
  if st not in ('live', 'ended', 'cancelled') then raise exception 'bad_status'; end if;
  update public.parties set status = st, ended_at = case when st in ('ended', 'cancelled') then now() else ended_at end
    where id = pid and (host = auth.uid() or public.is_owner()) and status not in ('ended', 'cancelled');
  if not found then raise exception 'not_yours'; end if;
end $$;
-- the suggestions board: MVP parties that are on now or coming up, with their automatic description
create or replace function public.party_board() returns table (id uuid, host uuid, host_name text, badge text, title text, release_id text, release_title text, starts_at timestamptz, status text, summary text, mvp boolean) language sql stable security definer set search_path = public as $$
  select p.id, p.host, pr.display_name, public.eff_badge(p.host), p.title, p.release_id, p.release_title, p.starts_at, p.status, p.summary, p.mvp
  from public.parties p join public.profiles pr on pr.id = p.host
  where p.status in ('scheduled', 'live') and p.starts_at > now() - interval '4 hours' order by p.mvp desc, (p.status = 'live') desc, p.starts_at limit 40
$$;

-- ---------- stems: instrumental / a cappella, sold with a license that can't be removed ----------
create table if not exists public.stem_offers (
  track_key text primary key check (char_length(track_key) between 1 and 200),
  owner uuid not null default auth.uid() references auth.users on delete cascade,
  title text not null default '' check (char_length(title) <= 160),
  enabled boolean not null default false,
  price_cents int not null default 0 check (price_cents between 0 and 150000),
  pay_link text check (pay_link is null or pay_link ~ '^https://buy\.stripe\.com/[A-Za-z0-9_/-]+$'),
  holder text not null default '' check (char_length(holder) <= 200), year int check (year is null or year between 1900 and 2200),
  pro text not null default '' check (char_length(pro) <= 200), terms text not null default '' check (char_length(terms) <= 4000),
  seller_code text,
  want boolean, want_price int, want_link text, want_at timestamptz, confirm_hash text, confirmed boolean not null default false, stripe_ok boolean,
  changed_at timestamptz,
  files jsonb not null default '[]'::jsonb, scan jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create table if not exists public.stem_keys (file_id text primary key check (char_length(file_id) between 1 and 80), track_key text not null references public.stem_offers on delete cascade, k text not null check (char_length(k) between 40 and 64));
create table if not exists public.stem_requests (id uuid primary key default gen_random_uuid(), track_key text not null references public.stem_offers on delete cascade, buyer uuid not null default auth.uid() references auth.users on delete cascade, status text not null default 'started' check (status in ('started', 'paid')), created_at timestamptz not null default now());
create sequence if not exists public.stem_wm_seq start 10007;
create table if not exists public.stem_licenses (
  id bigserial primary key, track_key text not null, title text not null default '', buyer uuid not null, seller uuid not null,
  buyer_code text not null, seller_code text not null, request_id uuid unique, stripe_session text unique, amount int, currency text, email text,
  holder text not null default '', year int, pro text not null default '', terms text not null, wm bigint not null unique, created_at timestamptz not null default now()
);
create table if not exists public.stem_codes (seller uuid not null, code text not null, created_at timestamptz not null default now(), primary key (seller, code));
create table if not exists public.stem_flags (id bigserial primary key, wm bigint, track_key text, reporter uuid default auth.uid(), context text, note text, created_at timestamptz not null default now());
create table if not exists public.stem_prints (track_key text not null references public.stem_offers on delete cascade, h int not null, primary key (track_key, h));
create table if not exists public.mail_out (id bigserial primary key, to_user uuid, to_email text, subject text not null, body text not null, created_at timestamptz not null default now(), sent_at timestamptz, error text);
alter table public.profiles add column if not exists resale_flags int not null default 0;

insert into public.sk_migrations (version, name) values ('0005', 'v3_19') on conflict (version) do nothing;
