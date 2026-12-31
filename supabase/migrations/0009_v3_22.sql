-- ============================================================================
-- migration 0009 · 3.22 · community songs, seller checks, calling cards (3.23: card colours, Master cards)
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- =====================================================================================================
-- 3.22: community songs, seller checks (72 hours), calling cards
-- =====================================================================================================
-- ---------- community: accounts share their own songs (and lyrics); visitors can listen ----------
create table if not exists public.community_tracks (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  title text not null check (char_length(btrim(title)) between 1 and 120),
  lyrics text not null default '' check (char_length(lyrics) <= 20000),
  audio_path text not null unique check (audio_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9_-]{6,40}\.(mp3|wav|m4a|ogg|opus|flac)$'),
  dur real not null default 0 check (dur between 0 and 3600),
  bytes bigint not null default 0 check (bytes between 0 and 52428800),
  buy_url text check (buy_url is null or (buy_url ~ '^https://[^[:space:]<>"]{4,}$' and char_length(buy_url) <= 500)),
  price_note text check (price_note is null or char_length(price_note) <= 40),
  rights_ok boolean not null check (rights_ok),
  hidden boolean not null default false,
  reports int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists community_tracks_new on public.community_tracks (created_at desc);
create index if not exists community_tracks_user on public.community_tracks (user_id);
create table if not exists public.community_reports (
  track_id uuid not null references public.community_tracks on delete cascade,
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  reason text not null check (reason in ('rights', 'hate', 'sexual', 'spam', 'other')),
  note text check (note is null or char_length(note) <= 300),
  at timestamptz not null default now(), primary key (track_id, user_id));
alter table public.community_tracks enable row level security; alter table public.community_reports enable row level security;
-- seller checks come first: the share rule below asks can_sell()
create table if not exists public.seller_checks (
  user_id uuid primary key references auth.users on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'approved', 'denied')),
  kinds text[] not null default '{}' check (kinds <@ array['music', 'stems', 'merch', 'magazine']::text[]),
  code text not null check (code ~ '^sk-[a-z0-9]{8}$'),
  links jsonb not null default '[]'::jsonb check (jsonb_typeof(links) = 'array' and jsonb_array_length(links) <= 12),
  submitted_at timestamptz not null default now(), decided_at timestamptz,
  note text check (note is null or char_length(note) <= 500));
alter table public.seller_checks enable row level security;
drop policy if exists "own seller check" on public.seller_checks; create policy "own seller check" on public.seller_checks for select to authenticated using (user_id = auth.uid() or public.is_owner());
create or replace function public.can_sell(uid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select uid is not null and (public.is_owner_id(uid) or exists (select 1 from public.seller_checks where user_id = uid and status = 'approved'))
$$;
create or replace function public.community_room() returns boolean language sql stable security definer set search_path = public as $$
  select public.is_owner() or ((select count(*) from public.community_tracks where user_id = auth.uid() and created_at > now() - interval '24 hours') < 10
    and (select count(*) from public.community_tracks where user_id = auth.uid()) < 50)
$$;
drop policy if exists "read shared songs" on public.community_tracks; create policy "read shared songs" on public.community_tracks for select to anon, authenticated using (not hidden or user_id = auth.uid() or public.is_owner());
drop policy if exists "share own songs" on public.community_tracks; create policy "share own songs" on public.community_tracks for insert to authenticated
  with check (user_id = auth.uid() and not hidden and reports = 0 and split_part(audio_path, '/', 1) = auth.uid()::text and (buy_url is null or public.can_sell(auth.uid())) and public.community_room());
drop policy if exists "edit own songs" on public.community_tracks; create policy "edit own songs" on public.community_tracks for update to authenticated
  using (user_id = auth.uid() or public.is_owner()) with check (buy_url is null or public.can_sell(user_id));
drop policy if exists "remove own songs" on public.community_tracks; create policy "remove own songs" on public.community_tracks for delete to authenticated using (user_id = auth.uid() or public.is_owner());
-- only the site owner can hide, restore or reset reports; nobody can move a song to another account or file
create or replace function public.community_guard() returns trigger language plpgsql set search_path = public as $$   -- runs as the caller, so it can tell a listener's edit from the owner's
begin
  if new.user_id <> old.user_id or new.audio_path <> old.audio_path or new.created_at <> old.created_at then raise exception 'not allowed'; end if;
  if not public.is_owner() and current_user in ('authenticated', 'anon') then new.hidden := old.hidden; new.reports := old.reports; end if;
  return new;
end $$;
drop trigger if exists community_guard on public.community_tracks; create trigger community_guard before update on public.community_tracks for each row execute function public.community_guard();
create or replace function public.community_report(tid uuid, why text, n text) returns void language plpgsql security definer set search_path = public as $$
declare c int;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if (select count(*) from public.community_reports where user_id = auth.uid() and at > now() - interval '1 hour') >= 20 then raise exception 'rate'; end if;
  insert into public.community_reports (track_id, user_id, reason, note) values (tid, auth.uid(), why, nullif(left(coalesce(n, ''), 300), '')) on conflict do nothing;
  if not found then return; end if;
  update public.community_tracks set reports = reports + 1, hidden = hidden or reports + 1 >= 3 where id = tid returning reports into c;
  if c = 3 then perform public.dev_notify('community', 'A shared song was hidden', 'Three listeners reported it. Review it in Dev tools → Community & sellers.', tid::text); end if;
end $$;
create or replace function public.community_moderate(tid uuid, restore boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  update public.community_tracks set hidden = not restore, reports = case when restore then 0 else reports end where id = tid;
  if restore then delete from public.community_reports where track_id = tid; end if;
end $$;
grant select on public.community_tracks to anon, authenticated; grant insert, update, delete on public.community_tracks to authenticated;
revoke all on public.community_reports from anon, authenticated;
grant select on public.seller_checks to authenticated;

-- ---------- seller checks: proof that the work is yours, decided within 72 hours ----------
-- links: [{site, url, ref, found, checked_at, how}] · the code goes in a public profile's bio; the server function fetches the
-- page and looks for it (found = true). Spotify can be linked by its official sign-in instead. PRO, MLC and SoundExchange
-- entries carry a member ID or public repertoire link, reviewed by the site owner. Passwords for other sites are never asked for.
create or replace function public.verify_submit(k text[], l jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.seller_checks; clean jsonb := '[]'::jsonb; e jsonb;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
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
      status = case when seller_checks.status = 'approved' then 'approved' else 'pending' end, decided_at = case when seller_checks.status = 'approved' then seller_checks.decided_at end, note = null
    returning * into r;
  if r.status = 'pending' then perform public.dev_notify('seller', 'Seller check to review', coalesce((select display_name from public.profiles where id = auth.uid()), 'Someone') || ' asked to sell ' || array_to_string(k, ', ') || '. Decide within 72 hours.', auth.uid()::text); end if;
  return to_jsonb(r) || jsonb_build_object('due_at', r.submitted_at + interval '72 hours');
end $$;
create or replace function public.verify_state() returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(s) || jsonb_build_object('due_at', s.submitted_at + interval '72 hours', 'can_sell', public.can_sell(auth.uid())) from public.seller_checks s where s.user_id = auth.uid()
$$;
create or replace function public.verify_list() returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(to_jsonb(s) || jsonb_build_object('name', p.display_name, 'due_at', s.submitted_at + interval '72 hours') order by s.status = 'pending' desc, s.submitted_at)
    from public.seller_checks s left join public.profiles p on p.id = s.user_id where s.status = 'pending' or s.decided_at > now() - interval '30 days'), '[]'::jsonb);
end $$;
create or replace function public.verify_decide(uid uuid, ok boolean, n text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  update public.seller_checks set status = case when ok then 'approved' else 'denied' end, decided_at = now(), note = nullif(left(coalesce(n, ''), 500), '') where user_id = uid;
end $$;
-- the server function's side: read a check, and record what each public page showed (service role only)
create or replace function public.svc_verify_get(uid uuid) returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('code', code, 'links', links, 'status', status) from public.seller_checks where user_id = uid
$$;
create or replace function public.svc_verify_found(uid uuid, l jsonb) returns void language sql security definer set search_path = public as $$
  update public.seller_checks set links = l where user_id = uid and jsonb_typeof(l) = 'array' and jsonb_array_length(l) <= 12
$$;

-- ---------- calling cards: the shared picture for a profile link ----------
alter table public.profiles add column if not exists handle text check (handle is null or handle ~ '^[a-z0-9_.]{3,24}$');
create unique index if not exists profiles_handle on public.profiles (handle) where handle is not null;
alter table public.profiles add column if not exists card_url text check (card_url is null or (card_url ~ '^https://[^[:space:]<>"]{4,}$' and char_length(card_url) <= 600));
alter table public.profiles add column if not exists bio text check (bio is null or char_length(bio) <= 280);
-- 3.23: card colour and the Master card ('<finish>' or '<finish>+m'); only a Master (or the site owner) is shown the Master card
alter table public.profiles add column if not exists card_style text check (card_style is null or card_style ~ '^[a-z0-9-]{1,40}(\+m)?$');
create or replace function public.card_by_handle(h text) returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('name', display_name, 'bio', left(coalesce(bio, ''), 140), 'card', card_url, 'iq', iq, 'style', card_style, 'vinyl', vinyl,
    'owner', public.is_owner_id(id), 'master', (iq >= public.master_at() or public.is_owner_id(id)),
    'theme', case when card_style like '%+m' and (iq >= public.master_at() or public.is_owner_id(id) or public.eff_badge(id) = 'vip') then theme_url end)
  from public.profiles where handle = lower(h)
$$;
do $$ begin
  if to_regclass('storage.objects') is not null and to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('community', 'community', true, 52428800, array['audio/mpeg', 'audio/mp3', 'audio/wav', 'audio/x-wav', 'audio/wave', 'audio/mp4', 'audio/x-m4a', 'audio/aac', 'audio/ogg', 'audio/opus', 'audio/flac', 'audio/x-flac'])
      on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('cards', 'cards', true, 2097152, array['image/png'])
      on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
    execute 'drop policy if exists "community upload own folder" on storage.objects';
    execute $p$create policy "community upload own folder" on storage.objects for insert to authenticated with check (bucket_id = 'community' and split_part(name, '/', 1) = auth.uid()::text)$p$;
    execute 'drop policy if exists "community delete own folder" on storage.objects';
    execute $p$create policy "community delete own folder" on storage.objects for delete to authenticated using (bucket_id = 'community' and (split_part(name, '/', 1) = auth.uid()::text or public.is_owner()))$p$;
    execute 'drop policy if exists "cards upload own" on storage.objects';
    execute $p$create policy "cards upload own" on storage.objects for insert to authenticated with check (bucket_id = 'cards' and name = auth.uid()::text || '.png')$p$;
    execute 'drop policy if exists "cards replace own" on storage.objects';
    execute $p$create policy "cards replace own" on storage.objects for update to authenticated using (bucket_id = 'cards' and name = auth.uid()::text || '.png')$p$;
    execute 'drop policy if exists "cards delete own" on storage.objects';
    execute $p$create policy "cards delete own" on storage.objects for delete to authenticated using (bucket_id = 'cards' and name = auth.uid()::text || '.png')$p$;
  end if;
end $$;

-- signed-out visitors may only call the read-only helpers that page rules use; signed-in people keep the rest (each checks who is asking)
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig, p.proname as name from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' loop
    execute format('revoke execute on function %s from public, anon', f.sig);
    if f.name !~ '^(stripe_|svc_|mod_analyze$|iq_award$|dev_notify$|stem_code$|stems_settle$|stem_licenses_lock$|stem_offers_guard$|stem_price_locks_lock$|stem_marks_lock$|site_visitor_hash$|relay_domain$)' then execute format('grant execute on function %s to authenticated', f.sig); end if;
    if f.name in ('is_owner', 'can_post', 'has_badge', 'eff_badge', 'badge_rank', 'studio_view', 'master_at', 'lyric_accuracy', 'owner_ids', 'skip_stats', 'lyric_help_lines', 'party_board', 'stems_state', 'release_drops', 'relay_create', 'relay_inbox', 'relay_burn', 'record_visit', 'site_heartbeat', 'hp_voicing', 'card_by_handle') then execute format('grant execute on function %s to anon', f.sig); end if;
  end loop;
end $$;
revoke execute on function public.mod_ladder(uuid, text, text, text[], text, uuid) from public, anon, authenticated;
revoke execute on function public.mod_gate(uuid) from public, anon, authenticated;
-- another listener's cloud space or Storage+ status isn't anyone else's business (the upload check runs as the server)
revoke execute on function public.cloud_quota(uuid), public.is_owner_id(uuid), public.themes_quota() from public, anon, authenticated;

insert into public.sk_migrations (version, name) values ('0009', 'v3_22') on conflict (version) do nothing;
