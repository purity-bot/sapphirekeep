-- ============================================================================
-- migration 0013 · 3.24 · Listeners: what Sapphire learns follows your account; songs downloaded and shared in a sound mode
-- Safe to run again. Recorded in public.sk_migrations.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- ---------- Sapphire learns: one row per account (song tuning, blend taste, voice, lyric-sync lessons: numbers only) ----------
create table if not exists public.sapphire_learn (
  user_id uuid primary key default auth.uid() references auth.users on delete cascade,
  data jsonb not null default '{}'::jsonb,
  rev int not null default 1,
  updated_at timestamptz not null default now()
);
alter table public.sapphire_learn enable row level security;
drop policy if exists "learn own read" on public.sapphire_learn; create policy "learn own read" on public.sapphire_learn for select to authenticated using (user_id = auth.uid());
drop policy if exists "learn own delete" on public.sapphire_learn; create policy "learn own delete" on public.sapphire_learn for delete to authenticated using (user_id = auth.uid());
revoke all on public.sapphire_learn from anon; grant select, delete on public.sapphire_learn to authenticated;
-- save: base is the revision this device last had; a newer one from another device raises 'conflict:<rev>' so the app merges first
create or replace function public.learn_save(d jsonb, base int) returns int language plpgsql security definer set search_path = public as $$
declare cur public.sapphire_learn;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if pg_column_size(d) > 600000 then raise exception 'too_big'; end if;
  select * into cur from public.sapphire_learn where user_id = auth.uid() for update;
  if not found then insert into public.sapphire_learn (data) values (d); return 1; end if;
  if cur.rev <> coalesce(base, 0) then raise exception 'conflict:%', cur.rev; end if;
  update public.sapphire_learn set data = d, rev = cur.rev + 1, updated_at = now() where user_id = auth.uid(); return cur.rev + 1;
end $$;
revoke execute on function public.learn_save(jsonb, int) from public, anon; grant execute on function public.learn_save(jsonb, int) to authenticated;

-- ---------- sound-mode downloads and shares ----------
-- who may download in a sound mode: the paid tiers (and the site owner). ALPHA testers are added by migration 0014
create or replace function public.sound_dl_ok(uid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select uid is not null and (public.is_owner_id(uid) or public.eff_badge(uid) in ('critic', 'creator', 'vip'))
$$;
revoke execute on function public.sound_dl_ok(uuid) from public, anon, authenticated;
create table if not exists public.sound_downloads (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  track_key text check (track_key is null or char_length(track_key) between 3 and 200),   -- the artist's song; null for your own upload
  title text not null check (char_length(btrim(title)) between 1 and 120),
  mode text not null check (mode in ('standard', 'studio', 'spatial', 'mono', 'studioplus', '8d', 'shd', 'shdb')),
  mark text check (mark is null or mark ~ '^[A-Za-z0-9]{8,32}$'),
  to_user uuid references auth.users on delete cascade,
  path text unique check (path is null or path ~ '^[0-9a-f-]{36}/sd-[A-Za-z0-9_-]{6,40}\.(mp3|m4a|flac)$'),
  bytes bigint check (bytes is null or bytes between 1 and 157286400),
  status text not null default 'pending' check (status in ('pending', 'live', 'removed')),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '30 days'
);
create index if not exists sound_downloads_user on public.sound_downloads (user_id, created_at desc);
create index if not exists sound_downloads_to on public.sound_downloads (to_user, created_at desc) where to_user is not null;
alter table public.sound_downloads enable row level security;
drop policy if exists "sound downloads: sender and recipient" on public.sound_downloads;
create policy "sound downloads: sender and recipient" on public.sound_downloads for select to authenticated using (user_id = auth.uid() or (to_user = auth.uid() and status = 'live'));
revoke all on public.sound_downloads from anon; grant select on public.sound_downloads to authenticated;
create table if not exists public.sound_dl_marks (id uuid primary key references public.sound_downloads on delete cascade, mark_key text not null check (mark_key ~ '^[0-9a-f]{64}$'));
alter table public.sound_dl_marks enable row level security;
drop policy if exists "sound marks: the site owner" on public.sound_dl_marks; create policy "sound marks: the site owner" on public.sound_dl_marks for select to authenticated using (public.is_owner());
revoke all on public.sound_dl_marks from anon; grant select on public.sound_dl_marks to authenticated;

-- start a download (or a share with another member by their handle): the tier, the mode, a daily limit, the recipient.
-- An artist's song gets a hidden mark with its own key (returned once, to the person downloading); your own upload doesn't
create or replace function public.sound_dl_start(p_track text, p_title text, p_mode text, p_to text, p_mark text, p_path text) returns json language plpgsql security definer set search_path = public as $$
declare n int; rid uuid; sid uuid; k text;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'paused'; end if;
  if not public.sound_dl_ok(auth.uid()) then raise exception 'tier'; end if;
  if p_mode not in ('standard', 'studio', 'spatial', 'mono', 'studioplus', '8d', 'shd', 'shdb') then raise exception 'mode'; end if;
  select count(*) into n from public.sound_downloads where user_id = auth.uid() and created_at > now() - interval '1 day'; if n >= 30 then raise exception 'daily_limit'; end if;
  if p_track is not null and (p_mark is null or p_mark !~ '^[A-Za-z0-9]{8,32}$') then raise exception 'mark'; end if;
  if coalesce(btrim(p_to), '') <> '' then
    select p.id into rid from public.profiles p where p.handle = lower(btrim(p_to)); if rid is null then raise exception 'no_member'; end if;
    if rid = auth.uid() then raise exception 'self'; end if;
    if p_path is null or split_part(p_path, '/', 1) <> auth.uid()::text then raise exception 'bad_path'; end if;
  end if;
  insert into public.sound_downloads (track_key, title, mode, mark, to_user, path) values (p_track, btrim(p_title), p_mode, case when p_track is null then null else p_mark end, rid, case when rid is null then null else p_path end) returning sound_downloads.id into sid;
  if p_track is not null then k := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''); insert into public.sound_dl_marks (id, mark_key) values (sid, k); end if;
  if rid is null then update public.sound_downloads set status = 'live' where sound_downloads.id = sid; end if;   -- a download to this device: nothing to upload
  return json_build_object('id', sid, 'key', k);
end $$;
-- a share is up: it goes live and the recipient is told
create or replace function public.sound_dl_ready(p_id uuid, b bigint) returns void language plpgsql security definer set search_path = public as $$
declare r public.sound_downloads; has boolean; sz bigint; who text;
begin
  select * into r from public.sound_downloads where id = p_id and user_id = auth.uid() and status = 'pending' and to_user is not null; if not found then raise exception 'not_yours'; end if;
  if to_regclass('storage.objects') is not null then
    execute 'select count(*) > 0, max((metadata->>''size'')::bigint) from storage.objects where bucket_id = $1 and name = $2' into has, sz using 'sound-shares', r.path;
    if not has then raise exception 'no_file'; end if;
  end if;
  update public.sound_downloads set status = 'live', bytes = coalesce(sz, b) where id = p_id;
  select coalesce(display_name, 'A member') into who from public.profiles where id = auth.uid();
  insert into public.user_notifications (user_id, from_user, kind, title, body, link) values (r.to_user, auth.uid(), 'share', who || ' shared a song with you', '“' || r.title || '” in ' || r.mode || '. It stays for 30 days.', '#/shared');
end $$;
create or replace function public.sound_shares() returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('id', s.id, 'title', s.title, 'mode', s.mode, 'path', s.path, 'bytes', s.bytes, 'created_at', s.created_at, 'expires_at', s.expires_at, 'sent', s.user_id = auth.uid(),
    'from', coalesce(f.display_name, 'A member'), 'to', coalesce(t.display_name, 'A member')) order by s.created_at desc), '[]'::json)
  from public.sound_downloads s left join public.profiles f on f.id = s.user_id left join public.profiles t on t.id = s.to_user
  where s.to_user is not null and s.status = 'live' and s.expires_at > now() and (s.user_id = auth.uid() or s.to_user = auth.uid())
$$;
create or replace function public.sound_share_remove(p_id uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  update public.sound_downloads set status = 'removed' where id = p_id and (user_id = auth.uid() or to_user = auth.uid() or public.is_owner());
  if not found then raise exception 'not_yours'; end if;
end $$;
-- tracing a leaked file: every marked download of a song with its key (the site owner only)
create or replace function public.sound_dl_trace(p_track text) returns json language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  return coalesce((select json_agg(json_build_object('id', s.id, 'mark', s.mark, 'key', k.mark_key, 'mode', s.mode, 'by', coalesce(p.display_name, 'A member'), 'to', t.display_name, 'created_at', s.created_at) order by s.created_at)
    from public.sound_downloads s join public.sound_dl_marks k on k.id = s.id left join public.profiles p on p.id = s.user_id left join public.profiles t on t.id = s.to_user where s.track_key = p_track), '[]'::json);
end $$;
revoke execute on function public.sound_dl_start(text, text, text, text, text, text), public.sound_dl_ready(uuid, bigint), public.sound_shares(), public.sound_share_remove(uuid), public.sound_dl_trace(text) from public, anon;
grant execute on function public.sound_dl_start(text, text, text, text, text, text), public.sound_dl_ready(uuid, bigint), public.sound_shares(), public.sound_share_remove(uuid), public.sound_dl_trace(text) to authenticated;

do $$ begin
  if to_regclass('storage.objects') is not null and to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('sound-shares', 'sound-shares', false, 157286400, array['audio/mpeg', 'audio/mp4', 'audio/flac']) on conflict (id) do nothing;
    drop policy if exists "sound share upload own pending" on storage.objects;
    create policy "sound share upload own pending" on storage.objects for insert to authenticated with check (bucket_id = 'sound-shares' and split_part(name, '/', 1) = auth.uid()::text
      and exists (select 1 from public.sound_downloads s where s.path = name and s.user_id = auth.uid() and s.status = 'pending'));
    drop policy if exists "sound share read sender and recipient" on storage.objects;
    create policy "sound share read sender and recipient" on storage.objects for select to authenticated using (bucket_id = 'sound-shares'
      and exists (select 1 from public.sound_downloads s where s.path = name and s.status = 'live' and s.expires_at > now() and (s.user_id = auth.uid() or s.to_user = auth.uid())));
  end if;
end $$;

insert into public.sk_migrations (version, name) values ('0013', 'v3_24_listen') on conflict (version) do nothing;
