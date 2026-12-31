-- ============================================================================
-- migration 0008 · 3.21 · passkeys, the 7-digit backup key, protected lyrics
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- ================= 3.21: accounts without email: passkeys and the 7-digit backup key =================
-- Passkey accounts are created by the server function with a private placeholder address that can't receive mail.
-- The device's passkey signs in (Supabase Auth's own passkeys). The 7-digit backup key, with the Sapphire name, signs in on a
-- new device: only a peppered PBKDF2 hash is stored here (the pepper lives in the server function, never in the database),
-- 5 wrong tries lock that name for an hour, and each place gets 20 tries an hour. The key never changes.
create table if not exists public.sapphire_keys (
  user_id uuid primary key references auth.users on delete cascade,
  handle text not null unique check (handle ~ '^[a-z0-9_.]{3,24}$'),
  key_hash text not null check (key_hash ~ '^[0-9a-f]{64}$'), salt text not null check (salt ~ '^[0-9a-f]{32}$'),
  fails int not null default 0, locked_until timestamptz, created_at timestamptz not null default now(), last_used_at timestamptz
);
create table if not exists public.sapphire_key_tries (id bigserial primary key, ih text not null, kind text not null, at timestamptz not null default now());
alter table public.sapphire_keys enable row level security; alter table public.sapphire_key_tries enable row level security;
create or replace function public.svc_account_rate(ih text) returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.sapphire_key_tries where at < now() - interval '1 day';
  if (select count(*) from public.sapphire_key_tries where kind = 'create' and sapphire_key_tries.ih = svc_account_rate.ih and at > now() - interval '1 hour') >= 3 then raise exception 'account_rate'; end if;
  if (select count(*) from public.sapphire_key_tries where kind = 'create' and at > now() - interval '1 hour') >= 200 then raise exception 'account_rate'; end if;
  insert into public.sapphire_key_tries (ih, kind) values (svc_account_rate.ih, 'create');
end $$;
create or replace function public.svc_key_handle_free(h text) returns boolean language sql stable security definer set search_path = public as $$
  select lower(h) ~ '^[a-z0-9_.]{3,24}$' and not exists (select 1 from public.sapphire_keys where handle = lower(h))
$$;
create or replace function public.svc_key_save(uid uuid, h text, kh text, salt text) returns void language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.sapphire_keys where user_id = uid) then raise exception 'key_exists' using hint = 'Your backup key never changes.'; end if;
  if exists (select 1 from public.sapphire_keys where handle = lower(h)) then raise exception 'handle_taken'; end if;
  insert into public.sapphire_keys (user_id, handle, key_hash, salt) values (uid, lower(h), kh, svc_key_save.salt);
end $$;
create or replace function public.svc_key_lookup(h text, ih text) returns jsonb language plpgsql security definer set search_path = public as $$
declare r record;
begin
  delete from public.sapphire_key_tries where at < now() - interval '1 day';
  if (select count(*) from public.sapphire_key_tries t where t.kind = 'try' and t.ih = svc_key_lookup.ih and t.at > now() - interval '1 hour') >= 20 then raise exception 'ip_rate'; end if;
  insert into public.sapphire_key_tries (ih, kind) values (svc_key_lookup.ih, 'try');
  select * into r from public.sapphire_keys where handle = lower(h); if not found then return null; end if;
  if r.locked_until is not null and r.locked_until > now() then raise exception 'locked' using hint = to_char(r.locked_until at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'); end if;
  return jsonb_build_object('user_id', r.user_id, 'key_hash', r.key_hash, 'salt', r.salt);
end $$;
create or replace function public.svc_key_result(uid uuid, ok boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if ok then update public.sapphire_keys set fails = 0, locked_until = null, last_used_at = now() where user_id = uid;
  else update public.sapphire_keys set fails = case when fails + 1 >= 5 then 0 else fails + 1 end, locked_until = case when fails + 1 >= 5 then now() + interval '1 hour' else locked_until end where user_id = uid; end if;
end $$;
-- for the signed-in person: whether they have a backup key (never the key itself)
create or replace function public.key_status() returns jsonb language sql stable security definer set search_path = public as $$
  select case when auth.uid() is null then null else coalesce((select jsonb_build_object('has_key', true, 'handle', handle, 'created_at', created_at, 'last_used_at', last_used_at) from public.sapphire_keys where user_id = auth.uid()), jsonb_build_object('has_key', false)) end
$$;

-- ================= 3.21: protected lyrics live on the server, for signed-in listeners only =================
-- With "All rights reserved" lyrics and the shield on, publishing uploads the lyrics here and leaves them out of the site file,
-- so the page's code never contains them for visitors. Signed-in listeners read them; only the artist writes.
create table if not exists public.protected_lyrics (track_key text primary key check (char_length(track_key) between 1 and 200),
  lyrics text not null check (char_length(lyrics) <= 8000), sync jsonb, updated_at timestamptz not null default now());
alter table public.protected_lyrics enable row level security;
drop policy if exists "signed in reads protected lyrics" on public.protected_lyrics; create policy "signed in reads protected lyrics" on public.protected_lyrics for select to authenticated using (true);
drop policy if exists "artist writes protected lyrics" on public.protected_lyrics; create policy "artist writes protected lyrics" on public.protected_lyrics for all to authenticated using (public.is_owner()) with check (public.is_owner());
revoke all on public.protected_lyrics from anon;
grant select, insert, update, delete on public.protected_lyrics to authenticated;

-- table access (row rules above still apply)
grant select on public.lyric_help_open, public.parties to anon, authenticated;
grant insert, update, delete on public.lyric_help_open to authenticated;
grant select on public.release_reminders to authenticated;
grant select on public.lyric_help, public.skip_map_uses, public.stem_licenses, public.stem_requests, public.stem_flags to authenticated;
-- stems live in Supabase Storage (bucket "stems"), encrypted on the artist's device before upload; only the artist writes there
do $$ begin
  if to_regclass('storage.objects') is not null and to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public, file_size_limit) values ('stems', 'stems', false, 524288000) on conflict (id) do nothing;
    drop policy if exists "artist writes stems" on storage.objects; create policy "artist writes stems" on storage.objects for insert to authenticated with check (bucket_id = 'stems' and public.is_owner());
    drop policy if exists "artist replaces stems" on storage.objects; create policy "artist replaces stems" on storage.objects for update to authenticated using (bucket_id = 'stems' and public.is_owner());
    drop policy if exists "artist removes stems" on storage.objects; create policy "artist removes stems" on storage.objects for delete to authenticated using (bucket_id = 'stems' and public.is_owner());
    drop policy if exists "signed in reads encrypted stems" on storage.objects; create policy "signed in reads encrypted stems" on storage.objects for select to authenticated using (bucket_id = 'stems');
  end if;
end $$;

insert into public.sk_migrations (version, name) values ('0008', 'v3_21') on conflict (version) do nothing;
