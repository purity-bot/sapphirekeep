-- migration 0020 · 3.25 · every account publishes: projects with songs, magazine stories and merch
-- Every signed-in member can publish projects (single, EP, album or mixtape, with a cover and up to 40 songs with lyrics),
-- magazine stories and merch. Each shows on the member's profile and in the Community feed (the artist's own Library, Merch and
-- Magazine stay the artist's). It goes public at once, after the server checks the words:
--   lyrics are refused only for hate speech or sexual content involving minors; titles, descriptions, stories and merch text
--   are also refused for harassment or threats. Swearing and insults are art here, so they pass.
-- Pictures can't be judged inside the database: covers and photos are limited by type and size, three reports hide anything,
-- and the artist can restore or remove it (Dev tools → Community & sellers).
-- Selling (a payment or store link) needs an approved seller check for that kind (music, magazine, merch); the artist always can.
-- Files live in the public "members" bucket, in the member's own folder, and count against the same cloud space as theme songs
-- (cloud_quota: 100 MB × the badge's storage boost, more for Masters, +635 GB with Storage+; the artist has no practical limit).
-- At most 10 new items a day and 200 in all per member (the artist has no limit). Everything goes through the functions below:
-- members can read, but never write these tables directly.
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());

create table if not exists public.member_items (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  kind text not null check (kind in ('project', 'story', 'merch')),
  title text not null check (char_length(btrim(title)) between 1 and 120),
  body text not null default '' check (char_length(body) <= 20000),
  cover_path text check (cover_path is null or cover_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9_-]{6,40}\.(jpg|jpeg|png|webp)$'),
  project_type text check (project_type is null or project_type in ('single', 'ep', 'album', 'mixtape')),
  genre text check (genre is null or char_length(genre) <= 40),
  price_note text check (price_note is null or char_length(price_note) <= 40),
  buy_url text check (buy_url is null or (buy_url ~ '^https://[^[:space:]<>"]{4,}$' and char_length(buy_url) <= 500)),
  rights_ok boolean not null check (rights_ok),
  hidden boolean not null default false,
  reports int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((kind = 'project') = (project_type is not null))
);
create index if not exists member_items_feed on public.member_items (kind, created_at desc) where not hidden;
create index if not exists member_items_user on public.member_items (user_id, created_at desc);
create table if not exists public.member_tracks (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.member_items on delete cascade,
  user_id uuid not null references auth.users on delete cascade,
  pos int not null check (pos between 1 and 40),
  title text not null check (char_length(btrim(title)) between 1 and 120),
  lyrics text not null default '' check (char_length(lyrics) <= 20000),
  audio_path text not null unique check (audio_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9_-]{6,40}\.(mp3|wav|m4a|ogg|opus|flac)$'),
  dur real not null default 0 check (dur between 0 and 3600),
  bytes bigint not null check (bytes between 1 and 52428800),
  created_at timestamptz not null default now(),
  unique (item_id, pos) deferrable initially deferred   -- songs move up in one step when one is removed
);
create index if not exists member_tracks_user on public.member_tracks (user_id);
create table if not exists public.member_reports (
  item_id uuid not null references public.member_items on delete cascade,
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  reason text not null check (reason in ('rights', 'hate', 'sexual', 'spam', 'other')),
  at timestamptz not null default now(),
  primary key (item_id, user_id)
);
create index if not exists member_reports_user on public.member_reports (user_id, at);
alter table public.member_items enable row level security; alter table public.member_tracks enable row level security; alter table public.member_reports enable row level security;
drop policy if exists "member items: public unless hidden" on public.member_items;
create policy "member items: public unless hidden" on public.member_items for select to anon, authenticated using (not hidden or user_id = (select auth.uid()) or (select public.is_owner()));
drop policy if exists "member tracks: with their project" on public.member_tracks;
create policy "member tracks: with their project" on public.member_tracks for select to anon, authenticated
  using (exists (select 1 from public.member_items i where i.id = item_id and (not i.hidden or i.user_id = (select auth.uid()) or (select public.is_owner()))));
revoke all on public.member_items, public.member_tracks, public.member_reports from anon, authenticated;
grant select on public.member_items, public.member_tracks to anon, authenticated;

-- the words: null when fine, otherwise the reason (lyrics are judged leniently, everything else a little more strictly)
create or replace function public.member_words(t text, lyrics boolean) returns text language plpgsql stable security definer set search_path = public as $$
declare m record;
begin
  if coalesce(btrim(t), '') = '' then return null; end if;
  select * into m from public.mod_analyze(t, false, null, 0);
  if m.flag = 'csam' or m.why = 'Hate speech' then return m.why; end if;
  if not lyrics and m.why = 'Harassment or a threat' then return m.why; end if;
  return null;
end $$;
-- the file must be in the member's own folder and really uploaded (when Storage is there)
create or replace function public.member_file_ok(uid uuid, p text) returns boolean language plpgsql stable security definer set search_path = public as $$
declare has boolean;
begin
  if p is null then return true; end if;
  if split_part(p, '/', 1) <> uid::text then return false; end if;
  if to_regclass('storage.objects') is null then return true; end if;
  execute 'select count(*) > 0 from storage.objects where bucket_id = $1 and name = $2' into has using 'members', p;
  return has;
end $$;
-- selling: the artist always; others need an approved check that covers this kind
create or replace function public.member_can_sell(uid uuid, k text) returns boolean language sql stable security definer set search_path = public as $$
  select public.is_owner_id(uid) or exists (select 1 from public.seller_checks s where s.user_id = uid and s.status = 'approved'
    and (case k when 'project' then 'music' when 'story' then 'magazine' else 'merch' end) = any (s.kinds))
$$;
revoke execute on function public.member_words(text, boolean), public.member_file_ok(uuid, text), public.member_can_sell(uuid, text) from public, anon, authenticated;

-- add or change a project, story or merch item: returns its id
create or replace function public.member_item_save(p jsonb) returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); iid uuid := nullif(p->>'id', '')::uuid; cur public.member_items; k text := p->>'kind'; bad text;
        t text := btrim(coalesce(p->>'title', '')); b text := coalesce(p->>'body', ''); cov text := nullif(p->>'cover_path', ''); u text := nullif(btrim(coalesce(p->>'buy_url', '')), '');
        pt text := nullif(p->>'project_type', ''); g text := nullif(btrim(coalesce(p->>'genre', '')), ''); pn text := nullif(btrim(coalesce(p->>'price_note', '')), '');
begin
  if me is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'paused'; end if;
  if iid is not null then
    select * into cur from public.member_items where id = iid for update; if not found then raise exception 'not_found'; end if;
    if cur.user_id <> me and not public.is_owner() then raise exception 'not_yours'; end if;
    k := cur.kind;
  elsif k is null or k not in ('project', 'story', 'merch') then raise exception 'bad_kind';
  elsif not public.is_owner() then
    if (select count(*) from public.member_items where user_id = me and created_at > now() - interval '24 hours') >= 10 then raise exception 'day_limit'; end if;
    if (select count(*) from public.member_items where user_id = me) >= 200 then raise exception 'total_limit'; end if;
  end if;
  if coalesce((p->>'rights_ok')::boolean, false) is not true then raise exception 'rights'; end if;
  if k = 'project' and coalesce(pt, '') not in ('single', 'ep', 'album', 'mixtape') then raise exception 'bad_type'; end if;
  bad := coalesce(public.member_words(t, false), public.member_words(b, false), public.member_words(g, false), public.member_words(pn, false));
  if bad is not null then raise exception 'words:%', bad; end if;
  if not public.member_file_ok(coalesce(cur.user_id, me), cov) then raise exception 'bad_file'; end if;
  if u is not null and not public.member_can_sell(coalesce(cur.user_id, me), k) then raise exception 'seller'; end if;
  if iid is null then
    insert into public.member_items (kind, title, body, cover_path, project_type, genre, price_note, buy_url, rights_ok)
      values (k, t, b, cov, case when k = 'project' then pt end, g, pn, u, true) returning id into iid;
  else
    update public.member_items set title = t, body = b, cover_path = cov, project_type = case when k = 'project' then pt end, genre = g, price_note = pn, buy_url = u, updated_at = now() where id = iid;
  end if;
  return iid;
end $$;
-- add a song to your project (the file is uploaded first, into your folder of the members bucket)
create or replace function public.member_track_add(iid uuid, t text, ly text, p text, d real, b bigint) returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); it public.member_items; n int; tid uuid; bad text;
begin
  if me is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'paused'; end if;
  select * into it from public.member_items where id = iid for update; if not found then raise exception 'not_found'; end if;
  if it.user_id <> me and not public.is_owner() then raise exception 'not_yours'; end if;
  if it.kind <> 'project' then raise exception 'bad_kind'; end if;
  select count(*) into n from public.member_tracks where item_id = iid; if n >= 40 then raise exception 'track_limit'; end if;
  bad := coalesce(public.member_words(t, false), public.member_words(ly, true)); if bad is not null then raise exception 'words:%', bad; end if;
  if p is null or not public.member_file_ok(it.user_id, p) then raise exception 'bad_file'; end if;
  insert into public.member_tracks (item_id, user_id, pos, title, lyrics, audio_path, dur, bytes)
    values (iid, it.user_id, coalesce((select max(pos) from public.member_tracks where item_id = iid), 0) + 1, btrim(coalesce(t, '')), coalesce(ly, ''), p, greatest(0, least(3600, coalesce(d, 0))), b)
    returning id into tid;
  update public.member_items set updated_at = now() where id = iid;
  return tid;
end $$;
create or replace function public.member_track_update(tid uuid, t text, ly text) returns void language plpgsql security definer set search_path = public as $$
declare r public.member_tracks; bad text;
begin
  select * into r from public.member_tracks where id = tid; if not found then raise exception 'not_found'; end if;
  if r.user_id <> auth.uid() and not public.is_owner() then raise exception 'not_yours'; end if;
  bad := coalesce(public.member_words(t, false), public.member_words(ly, true)); if bad is not null then raise exception 'words:%', bad; end if;
  update public.member_tracks set title = btrim(coalesce(t, '')), lyrics = coalesce(ly, '') where id = tid;
end $$;
-- remove a song: returns its file so the page can delete it; the songs after it move up
create or replace function public.member_track_remove(tid uuid) returns text language plpgsql security definer set search_path = public as $$
declare r public.member_tracks;
begin
  select * into r from public.member_tracks where id = tid; if not found then raise exception 'not_found'; end if;
  if r.user_id <> auth.uid() and not public.is_owner() then raise exception 'not_yours'; end if;
  delete from public.member_tracks where id = tid;
  update public.member_tracks set pos = pos - 1 where item_id = r.item_id and pos > r.pos;
  return r.audio_path;
end $$;
-- remove an item: returns every file it used (its cover and songs)
create or replace function public.member_item_remove(iid uuid) returns text[] language plpgsql security definer set search_path = public as $$
declare it public.member_items; files text[];
begin
  select * into it from public.member_items where id = iid; if not found then raise exception 'not_found'; end if;
  if it.user_id <> auth.uid() and not public.is_owner() then raise exception 'not_yours'; end if;
  select coalesce(array_agg(audio_path), '{}') into files from public.member_tracks where item_id = iid;
  if it.cover_path is not null then files := files || it.cover_path; end if;
  delete from public.member_items where id = iid;
  return files;
end $$;
-- three reports from different members hide an item until the artist looks
create or replace function public.member_report(iid uuid, why text) returns void language plpgsql security definer set search_path = public as $$
declare c int; it public.member_items;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if why not in ('rights', 'hate', 'sexual', 'spam', 'other') then why := 'other'; end if;
  select * into it from public.member_items where id = iid; if not found then raise exception 'not_found'; end if;
  if it.user_id = auth.uid() then raise exception 'own_item'; end if;
  if (select count(*) from public.member_reports where user_id = auth.uid() and at > now() - interval '1 hour') >= 20 then raise exception 'rate'; end if;
  insert into public.member_reports (item_id, user_id, reason) values (iid, auth.uid(), why) on conflict do nothing;
  if not found then return; end if;
  update public.member_items set reports = reports + 1, hidden = hidden or reports + 1 >= 3 where id = iid returning reports into c;
  if c = 3 then perform public.dev_notify('community', 'A member’s ' || case it.kind when 'project' then 'project' when 'story' then 'story' else 'merch item' end || ' was hidden',
    'Three members reported “' || left(it.title, 60) || '”. Review it in Dev tools → Community & sellers.', iid::text); end if;
end $$;
create or replace function public.member_moderate(iid uuid, restore boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  update public.member_items set hidden = not restore, reports = case when restore then 0 else reports end where id = iid;
  if restore then delete from public.member_reports where item_id = iid; end if;
end $$;
-- one item as the page shows it: the item, its songs and its maker
create or replace function public.member_item_json(it public.member_items) returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(it) - 'rights_ok' || jsonb_build_object(
    'by', jsonb_build_object('id', p.id, 'name', coalesce(p.display_name, 'Member'), 'handle', p.handle, 'badge', public.eff_badge(it.user_id), 'iq', coalesce(p.iq, 0), 'owner', public.is_owner_id(it.user_id)),
    'tracks', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'pos', t.pos, 'title', t.title, 'lyrics', t.lyrics, 'audio_path', t.audio_path, 'dur', t.dur) order by t.pos) from public.member_tracks t where t.item_id = it.id), '[]'::jsonb),
    'mine', it.user_id = auth.uid())
  from (select 1) one left join public.profiles p on p.id = it.user_id
$$;
revoke execute on function public.member_item_json(public.member_items) from public, anon, authenticated;
-- the Community feed: newest first, one kind or all, 40 at a time
create or replace function public.member_feed(k text, before timestamptz, lim int) returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(public.member_item_json(i) order by i.created_at desc), '[]'::jsonb) from (
    select * from public.member_items where (k is null or k = '' or kind = k) and created_at < coalesce(before, 'infinity')
      and (not hidden or user_id = auth.uid() or public.is_owner()) order by created_at desc limit greatest(1, least(coalesce(lim, 40), 100))) i
$$;
-- everything one member has published (their profile)
create or replace function public.member_page(uid uuid) returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(public.member_item_json(i) order by i.created_at desc), '[]'::jsonb) from (
    select * from public.member_items where user_id = uid and (not hidden or user_id = auth.uid() or public.is_owner()) order by created_at desc limit 200) i
$$;
-- your room: cloud space and today's items
create or replace function public.member_room() returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('used', public.cloud_used(), 'quota', public.cloud_quota(auth.uid()), 'today', (select count(*) from public.member_items where user_id = auth.uid() and created_at > now() - interval '24 hours'),
    'total', (select count(*) from public.member_items where user_id = auth.uid()), 'owner', public.is_owner(),
    'sell', jsonb_build_object('project', public.member_can_sell(auth.uid(), 'project'), 'story', public.member_can_sell(auth.uid(), 'story'), 'merch', public.member_can_sell(auth.uid(), 'merch')))
  where auth.uid() is not null
$$;
-- the artist's list of everything reported or hidden
create or replace function public.member_held() returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(public.member_item_json(i) || jsonb_build_object('why', (select array_agg(distinct r.reason) from public.member_reports r where r.item_id = i.id)) order by i.hidden desc, i.reports desc)
    from public.member_items i where i.hidden or i.reports > 0), '[]'::jsonb);
end $$;
revoke execute on function public.member_item_save(jsonb), public.member_track_add(uuid, text, text, text, real, bigint), public.member_track_update(uuid, text, text), public.member_track_remove(uuid),
  public.member_item_remove(uuid), public.member_report(uuid, text), public.member_moderate(uuid, boolean), public.member_room(), public.member_held(), public.member_feed(text, timestamptz, int), public.member_page(uuid) from public, anon;
grant execute on function public.member_item_save(jsonb), public.member_track_add(uuid, text, text, text, real, bigint), public.member_track_update(uuid, text, text), public.member_track_remove(uuid),
  public.member_item_remove(uuid), public.member_report(uuid, text), public.member_moderate(uuid, boolean), public.member_room(), public.member_held() to authenticated;
grant execute on function public.member_feed(text, timestamptz, int), public.member_page(uuid) to anon, authenticated;

-- cloud space now counts theme songs and members' files together (one trigger, one total)
create or replace function public.cloud_used() returns bigint language plpgsql stable security definer set search_path = public as $$
begin
  if to_regclass('storage.objects') is null or auth.uid() is null then return 0; end if;
  return coalesce((select sum(coalesce((o.metadata->>'size')::bigint, 0)) from storage.objects o where o.bucket_id in ('themes', 'members') and split_part(o.name, '/', 1) = auth.uid()::text), 0);
end $$;
create or replace function public.themes_quota() returns trigger language plpgsql security definer set search_path = public as $$
declare uid uuid; used bigint; sz bigint;
begin
  if new.bucket_id not in ('themes', 'members') then return new; end if;
  sz := coalesce((new.metadata->>'size')::bigint, 0); if sz = 0 then return new; end if;
  uid := nullif(split_part(new.name, '/', 1), '')::uuid;
  select coalesce(sum(coalesce((o.metadata->>'size')::bigint, 0)), 0) into used from storage.objects o where o.bucket_id in ('themes', 'members') and split_part(o.name, '/', 1) = uid::text and o.id <> new.id;
  if used + sz > public.cloud_quota(uid) then raise exception 'over_quota'; end if;
  return new;
exception when invalid_text_representation then raise exception 'bad_path';
end $$;
revoke execute on function public.themes_quota() from public, anon, authenticated;
do $$ begin
  if to_regclass('storage.objects') is not null and to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('members', 'members', true, 52428800,
      array['image/jpeg', 'image/png', 'image/webp', 'audio/mpeg', 'audio/mp3', 'audio/wav', 'audio/x-wav', 'audio/wave', 'audio/mp4', 'audio/x-m4a', 'audio/aac', 'audio/ogg', 'audio/opus', 'audio/flac', 'audio/x-flac'])
      on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    drop policy if exists "members upload own folder" on storage.objects;
    create policy "members upload own folder" on storage.objects for insert to authenticated with check (bucket_id = 'members' and split_part(name, '/', 1) = (select auth.uid())::text);
    drop policy if exists "members read own folder" on storage.objects;
    create policy "members read own folder" on storage.objects for select to authenticated using (bucket_id = 'members' and (split_part(name, '/', 1) = (select auth.uid())::text or (select public.is_owner())));
    drop policy if exists "members delete own folder" on storage.objects;
    create policy "members delete own folder" on storage.objects for delete to authenticated using (bucket_id = 'members' and (split_part(name, '/', 1) = (select auth.uid())::text or (select public.is_owner())));
  end if;
end $$;
insert into public.sk_migrations (version, name) values ('0020', 'v3_25_members') on conflict (version) do nothing;
