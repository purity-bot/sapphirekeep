-- ============================================================================
-- migration 0010 · 3.23 · the Renaissance studio library
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- =====================================================================================================
-- 3.23: Renaissance studio library (256 GB of stems and samples in the cloud, with Storage+)
-- =====================================================================================================
create table if not exists public.ren_items (
  id bigint generated always as identity primary key,
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  id_text text not null check (id_text ~ '^ren-[A-Za-z0-9_-]{4,40}$'),
  path text not null unique check (path ~ '^[0-9a-f-]{36}/ren-[A-Za-z0-9_-]{4,40}\.wav$'),
  name text not null check (char_length(btrim(name)) between 1 and 120),
  kind text not null default 'stem' check (kind in ('mix', 'vocals', 'adlibs', 'beat', 'upload', 'sample', 'stem')),
  bytes bigint not null check (bytes between 1 and 4294967296),
  created_at timestamptz not null default now(),
  unique (user_id, id_text)
);
create index if not exists ren_items_user on public.ren_items (user_id);
alter table public.ren_items enable row level security;
-- only ever checks the caller's own Storage+ and space, so it can't be used to look at anyone else
create or replace function public.ren_cloud_ok(add_bytes bigint) returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is not null
     and (public.is_owner_id(auth.uid()) or coalesce((select storage_plus_until from public.profiles where id = auth.uid()), '-infinity') > now())
     and coalesce((select sum(bytes) from public.ren_items where user_id = auth.uid()), 0) + add_bytes <= 256000000000
$$;
revoke execute on function public.ren_cloud_ok(bigint) from public, anon;
grant execute on function public.ren_cloud_ok(bigint) to authenticated;
drop policy if exists "ren items own read" on public.ren_items; create policy "ren items own read" on public.ren_items for select to authenticated using (user_id = auth.uid());
drop policy if exists "ren items own add" on public.ren_items; create policy "ren items own add" on public.ren_items for insert to authenticated
  with check (user_id = auth.uid() and split_part(path, '/', 1) = auth.uid()::text and public.ren_cloud_ok(bytes));
drop policy if exists "ren items own delete" on public.ren_items; create policy "ren items own delete" on public.ren_items for delete to authenticated using (user_id = auth.uid());
grant select, insert, delete on public.ren_items to authenticated;
do $$ begin
  if to_regclass('storage.objects') is not null and to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('renaissance', 'renaissance', false, 2147483648, array['audio/wav', 'audio/x-wav', 'audio/wave']) on conflict (id) do nothing;
    drop policy if exists "ren upload own listed file" on storage.objects;
    create policy "ren upload own listed file" on storage.objects for insert to authenticated with check (bucket_id = 'renaissance' and split_part(name, '/', 1) = auth.uid()::text
      and exists (select 1 from public.ren_items i where i.path = name and i.user_id = auth.uid()));
    drop policy if exists "ren replace own file" on storage.objects;
    create policy "ren replace own file" on storage.objects for update to authenticated using (bucket_id = 'renaissance' and split_part(name, '/', 1) = auth.uid()::text);
    drop policy if exists "ren read own folder" on storage.objects;
    create policy "ren read own folder" on storage.objects for select to authenticated using (bucket_id = 'renaissance' and split_part(name, '/', 1) = auth.uid()::text);
    drop policy if exists "ren delete own folder" on storage.objects;
    create policy "ren delete own folder" on storage.objects for delete to authenticated using (bucket_id = 'renaissance' and split_part(name, '/', 1) = auth.uid()::text);
  end if;
end $$;

-- live updates for comments
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin alter publication supabase_realtime add table public.comments; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.lyric_notes; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.dev_notifications; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.badge_requests; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.user_notifications; exception when duplicate_object then null; end;
  end if;
end $$;

insert into public.sk_migrations (version, name) values ('0010', 'v3_23') on conflict (version) do nothing;
