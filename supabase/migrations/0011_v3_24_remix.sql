-- ============================================================================
-- migration 0011 · 3.24 · Remix: contests on the artist's songs, entries made in Renaissance, one vote per member, winners
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- ---------- contests: the site owner opens a song for remixing, with dates, rules and a prize ----------
create table if not exists public.remix_contests (
  id uuid primary key default gen_random_uuid(),
  track_key text not null check (char_length(track_key) between 3 and 200),
  title text not null check (char_length(btrim(title)) between 1 and 120),
  rules text not null default '' check (char_length(rules) <= 2000),
  prize text not null default '' check (char_length(prize) <= 300),
  opens_at timestamptz not null default now(),
  closes_at timestamptz not null,
  votes_close_at timestamptz not null,
  max_entries int not null default 2 check (max_entries between 1 and 5),
  bpm numeric check (bpm is null or bpm between 30 and 300),
  musical_key text check (musical_key is null or char_length(musical_key) <= 12),
  status text not null default 'open' check (status in ('open', 'closed')),
  created_at timestamptz not null default now(),
  check (closes_at > opens_at and votes_close_at >= closes_at)
);
create unique index if not exists remix_one_open_per_song on public.remix_contests (track_key) where status = 'open';
alter table public.remix_contests enable row level security;
drop policy if exists "remix contests are public" on public.remix_contests; create policy "remix contests are public" on public.remix_contests for select using (true);
grant select on public.remix_contests to anon, authenticated;

-- ---------- entries: a rendered remix (hidden mark inside), pending until its file is uploaded ----------
create table if not exists public.remix_entries (
  id uuid primary key default gen_random_uuid(),
  contest_id uuid not null references public.remix_contests on delete cascade,
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  title text not null check (char_length(btrim(title)) between 1 and 80),
  path text not null unique check (path ~ '^[0-9a-f-]{36}/remix-[A-Za-z0-9_-]{6,40}\.(mp3|m4a|webm|flac|wav)$'),
  seconds numeric not null check (seconds between 20 and 600),
  bytes bigint check (bytes is null or bytes between 1 and 104857600),   -- set when the file is up
  mark text not null check (mark ~ '^[A-Za-z0-9]{8,32}$'),
  status text not null default 'pending' check (status in ('pending', 'live', 'removed', 'winner', 'runner_up')),
  created_at timestamptz not null default now()
);
create index if not exists remix_entries_contest on public.remix_entries (contest_id, status);
alter table public.remix_entries enable row level security;
drop policy if exists "remix entries: live ones and your own" on public.remix_entries;
create policy "remix entries: live ones and your own" on public.remix_entries for select using (status in ('live', 'winner', 'runner_up') or user_id = auth.uid());
grant select on public.remix_entries to anon, authenticated;

-- ---------- the key of each entry's hidden mark: made by the server, given only to the remix's maker (once) and the site owner ----------
-- one key per entry, so nobody can put another person's mark into a file: tracing a leaked remix names the right account
create table if not exists public.remix_marks (
  entry_id uuid primary key references public.remix_entries on delete cascade,
  mark_key text not null check (mark_key ~ '^[0-9a-f]{64}$')
);
alter table public.remix_marks enable row level security;
drop policy if exists "remix marks: the site owner" on public.remix_marks; create policy "remix marks: the site owner" on public.remix_marks for select to authenticated using (public.is_owner());
revoke all on public.remix_marks from anon; grant select on public.remix_marks to authenticated;

-- ---------- votes: one per member per contest (it can move), never for your own remix ----------
create table if not exists public.remix_votes (
  contest_id uuid not null references public.remix_contests on delete cascade,
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  entry_id uuid not null references public.remix_entries on delete cascade,
  created_at timestamptz not null default now(),
  primary key (contest_id, user_id)
);
alter table public.remix_votes enable row level security;
drop policy if exists "remix votes: your own" on public.remix_votes; create policy "remix votes: your own" on public.remix_votes for select to authenticated using (user_id = auth.uid());
grant select on public.remix_votes to authenticated;

alter table public.profiles add column if not exists remix_wins int not null default 0;
-- the new IQ rules (remix_entry, remix_runner, remix_win) with the rest; rules you've edited are kept
insert into public.iq_rules (kind, points, max_points, daily_cap) values
  ('listen', 2, null, 10),
  ('rate', 2, null, 20),
  ('reply', 2, null, 30),
  ('replied', 2, null, 30),
  ('comment', 3, 3.9, 20),
  ('lyric_note', 6, null, 4),
  ('lyric_help', 6, null, 5),
  ('warm_thread', 6, null, 5),
  ('review', 8, 12.2, 3),
  ('artist_reply', 9, null, 5),
  ('streak7', 10, null, 1),
  ('remix_entry', 6, null, 2),
  ('remix_runner', 10, null, 0),
  ('remix_win', 12.2, null, 0),
  ('tip_bonus', 100, null, 1),
  ('first_comment', 6, null, 0),
  ('comments_10', 8, null, 0),
  ('comments_100', 12.2, null, 0),
  ('warning', -6, null, 0),
  ('pause', -12.2, null, 0),
  ('x_critic', 1.25, null, 0),
  ('x_creator', 1.5, null, 0),
  ('x_vip', 2, null, 0),
  ('master_at', 1000000, null, 0)
on conflict (kind) do nothing;

-- the phase a contest is in right now
create or replace function public.remix_phase(c public.remix_contests) returns text language sql stable as $$
  select case when c.status = 'closed' then 'results' when now() < c.opens_at then 'soon' when now() < c.closes_at then 'submit'
              when now() < c.votes_close_at then 'vote' else 'judging' end
$$;

create or replace function public.remix_open(tk text, ttl text, rls text, prz text, opens timestamptz, closes timestamptz, votes_close timestamptz, maxn int, tempo numeric, mkey text)
returns uuid language plpgsql security definer set search_path = public as $$
declare id uuid;
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  if exists (select 1 from public.remix_contests where track_key = tk and status = 'open') then raise exception 'already_open'; end if;
  insert into public.remix_contests (track_key, title, rules, prize, opens_at, closes_at, votes_close_at, max_entries, bpm, musical_key)
    values (tk, btrim(ttl), coalesce(rls, ''), coalesce(prz, ''), coalesce(opens, now()), closes, votes_close, coalesce(maxn, 2), tempo, mkey) returning remix_contests.id into id;
  return id;
end $$;

-- an entry: a signed-in member in good standing, during submissions, within the contest's limit, with a clean title
create or replace function public.remix_submit(cid uuid, ttl text, p text, secs numeric, mk text) returns json language plpgsql security definer set search_path = public as $$
declare c public.remix_contests; n int; m record; id uuid; k text;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'paused'; end if;
  select * into c from public.remix_contests where remix_contests.id = cid; if not found then raise exception 'no_contest'; end if;
  if public.remix_phase(c) <> 'submit' then raise exception 'not_open'; end if;
  -- an upload that never finished stops counting after an hour
  select count(*) into n from public.remix_entries where contest_id = cid and user_id = auth.uid() and status <> 'removed' and not (status = 'pending' and created_at < now() - interval '1 hour');
  if n >= c.max_entries then raise exception 'entry_limit:%', c.max_entries; end if;
  if split_part(p, '/', 1) <> auth.uid()::text then raise exception 'bad_path'; end if;
  select * into m from public.mod_analyze(btrim(coalesce(ttl, '')), false, null, 0);
  if m.flag <> 'green' then raise exception 'flagged'; end if;
  insert into public.remix_entries (contest_id, user_id, title, path, seconds, mark) values (cid, auth.uid(), btrim(ttl), p, secs, mk) returning remix_entries.id into id;
  k := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  insert into public.remix_marks (entry_id, mark_key) values (id, k);
  return json_build_object('id', id, 'key', k);
end $$;

-- the file is up: the entry goes live, and its maker earns IQ once per contest
create or replace function public.remix_ready(eid uuid, b bigint) returns void language plpgsql security definer set search_path = public as $$
declare e public.remix_entries; has boolean; sz bigint;
begin
  select * into e from public.remix_entries where id = eid and user_id = auth.uid() and status = 'pending'; if not found then raise exception 'not_yours'; end if;
  if to_regclass('storage.objects') is not null then   -- Supabase: the file must really be there
    execute 'select count(*) > 0, max((metadata->>''size'')::bigint) from storage.objects where bucket_id = $1 and name = $2' into has, sz using 'remixes', e.path;
    if not has then raise exception 'no_file'; end if;
  end if;
  update public.remix_entries set status = 'live', bytes = coalesce(sz, b) where id = eid;
  perform public.iq_award(auth.uid(), 'remix_entry', public.iq_pts('remix_entry', 0), e.contest_id::text);
end $$;

-- a vote (or a changed vote): members only, while voting is open, never your own entry
create or replace function public.remix_vote(eid uuid) returns void language plpgsql security definer set search_path = public as $$
declare e public.remix_entries; c public.remix_contests;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'paused'; end if;
  select * into e from public.remix_entries where id = eid and status = 'live'; if not found then raise exception 'no_entry'; end if;
  select * into c from public.remix_contests where id = e.contest_id;
  if public.remix_phase(c) not in ('submit', 'vote') then raise exception 'voting_closed'; end if;
  if e.user_id = auth.uid() then raise exception 'own_entry'; end if;
  insert into public.remix_votes (contest_id, user_id, entry_id) values (e.contest_id, auth.uid(), eid)
    on conflict (contest_id, user_id) do update set entry_id = excluded.entry_id, created_at = now();
end $$;

-- the board: every live entry with its maker; counts only once voting has closed (so nobody follows the crowd)
create or replace function public.remix_board(cid uuid) returns json language plpgsql stable security definer set search_path = public as $$
declare c public.remix_contests; ph text;
begin
  select * into c from public.remix_contests where id = cid; if not found then return null; end if; ph := public.remix_phase(c);
  return json_build_object('contest', row_to_json(c), 'phase', ph,
    'mine', (select entry_id from public.remix_votes where contest_id = cid and user_id = auth.uid()),
    'entries', coalesce((select json_agg(json_build_object('id', e.id, 'title', e.title, 'path', e.path, 'seconds', e.seconds, 'status', e.status, 'mine', e.user_id = auth.uid(),
        'by', coalesce(p.display_name, 'Listener'), 'handle', p.handle, 'badge', public.eff_badge(e.user_id), 'iq', p.iq, 'created_at', e.created_at,
        'votes', case when ph in ('judging', 'results') or public.is_owner() then (select count(*) from public.remix_votes v where v.entry_id = e.id) end) order by e.created_at)
      from public.remix_entries e left join public.profiles p on p.id = e.user_id
      where e.contest_id = cid and (e.status in ('live', 'winner', 'runner_up') or (e.user_id = auth.uid() and e.status = 'pending'))), '[]'::json));
end $$;

-- tracing a leaked remix: every entry of a contest with its mark key (the site owner only), removed ones too
create or replace function public.remix_trace(cid uuid) returns json language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  return coalesce((select json_agg(json_build_object('id', e.id, 'title', e.title, 'status', e.status, 'mark', e.mark, 'key', k.mark_key, 'user_id', e.user_id,
      'by', coalesce(p.display_name, 'Listener'), 'created_at', e.created_at) order by e.created_at)
    from public.remix_entries e join public.remix_marks k on k.entry_id = e.id left join public.profiles p on p.id = e.user_id where e.contest_id = cid), '[]'::json);
end $$;

-- an entry comes down: its maker (until voting closes) or the site owner
create or replace function public.remix_remove(eid uuid) returns void language plpgsql security definer set search_path = public as $$
declare e public.remix_entries; c public.remix_contests;
begin
  select * into e from public.remix_entries where id = eid; if not found then raise exception 'no_entry'; end if;
  select * into c from public.remix_contests where id = e.contest_id;
  if not (public.is_owner() or (e.user_id = auth.uid() and public.remix_phase(c) in ('submit', 'vote'))) then raise exception 'not_yours'; end if;
  update public.remix_entries set status = 'removed' where id = eid; delete from public.remix_votes where entry_id = eid;
end $$;

-- the owner picks the winner (and a runner-up) once submissions have closed: badges count, IQ, a notification
create or replace function public.remix_pick(cid uuid, first uuid, second uuid) returns void language plpgsql security definer set search_path = public as $$
declare c public.remix_contests; w public.remix_entries; r public.remix_entries;
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  select * into c from public.remix_contests where id = cid; if not found then raise exception 'no_contest'; end if;
  if c.status = 'closed' then raise exception 'already_closed'; end if;
  if now() < c.closes_at then raise exception 'still_open'; end if;
  select * into w from public.remix_entries where id = first and contest_id = cid and status = 'live'; if not found then raise exception 'no_entry'; end if;
  if second is not null then select * into r from public.remix_entries where id = second and contest_id = cid and status = 'live' and id <> first; if not found then raise exception 'no_entry'; end if; end if;
  update public.remix_entries set status = 'winner' where id = first;
  update public.profiles set remix_wins = remix_wins + 1 where id = w.user_id;
  perform public.iq_award(w.user_id, 'remix_win', public.iq_pts('remix_win', 0), cid::text);
  insert into public.user_notifications (user_id, kind, title, body, link) values (w.user_id, 'system', 'Your remix won', 'Your remix “' || w.title || '” won ' || c.title || '.', '#/remix/' || cid);
  if second is not null then
    update public.remix_entries set status = 'runner_up' where id = second;
    perform public.iq_award(r.user_id, 'remix_runner', public.iq_pts('remix_runner', 0), cid::text);
    insert into public.user_notifications (user_id, kind, title, body, link) values (r.user_id, 'system', 'Runner-up', 'Your remix “' || r.title || '” was runner-up in ' || c.title || '.', '#/remix/' || cid);
  end if;
  update public.remix_contests set status = 'closed' where id = cid;
end $$;

revoke execute on function public.remix_open(text, text, text, text, timestamptz, timestamptz, timestamptz, int, numeric, text) from public, anon;
revoke execute on function public.remix_submit(uuid, text, text, numeric, text) from public, anon;
revoke execute on function public.remix_ready(uuid, bigint) from public, anon;
revoke execute on function public.remix_trace(uuid) from public, anon;
revoke execute on function public.remix_vote(uuid) from public, anon;
revoke execute on function public.remix_remove(uuid) from public, anon;
revoke execute on function public.remix_pick(uuid, uuid, uuid) from public, anon;
grant execute on function public.remix_open(text, text, text, text, timestamptz, timestamptz, timestamptz, int, numeric, text), public.remix_submit(uuid, text, text, numeric, text),
  public.remix_ready(uuid, bigint), public.remix_trace(uuid), public.remix_vote(uuid), public.remix_remove(uuid), public.remix_pick(uuid, uuid, uuid) to authenticated;
grant execute on function public.remix_board(uuid) to anon, authenticated;

-- ---------- the files: your own folder, only for an entry you made; anyone can listen to live entries ----------
do $$ begin
  if to_regclass('storage.objects') is not null and to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('remixes', 'remixes', false, 104857600,
      array['audio/mpeg', 'audio/mp4', 'audio/webm', 'audio/flac', 'audio/wav', 'audio/x-wav']) on conflict (id) do nothing;
    drop policy if exists "remix upload own pending entry" on storage.objects;
    create policy "remix upload own pending entry" on storage.objects for insert to authenticated with check (bucket_id = 'remixes' and split_part(name, '/', 1) = auth.uid()::text
      and exists (select 1 from public.remix_entries e where e.path = name and e.user_id = auth.uid() and e.status = 'pending'));
    drop policy if exists "remix listen to live entries" on storage.objects;
    create policy "remix listen to live entries" on storage.objects for select using (bucket_id = 'remixes'
      and exists (select 1 from public.remix_entries e where e.path = name and (e.status in ('live', 'winner', 'runner_up') or e.user_id = auth.uid())));
  end if;
end $$;

insert into public.sk_migrations (version, name) values ('0011', 'v3_24_remix') on conflict (version) do nothing;
