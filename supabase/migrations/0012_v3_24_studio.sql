-- ============================================================================
-- migration 0012 · 3.24 · Renaissance cloud projects: open a project on any device
-- A project is its arrangement (tracks, clips, mixer, automation, patterns) as JSON plus the list of the audio it uses.
-- The artist's songs aren't uploaded (every device has them); your own audio travels through the Renaissance cloud
-- library (ren_items, Storage+). Saving checks who you are, how many projects you may keep, the size, and that nobody
-- saved a newer copy from another device in the meantime. Safe to run again; recorded in public.sk_migrations.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

create table if not exists public.ren_projects (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  lid text not null check (lid ~ '^[A-Za-z0-9_.:-]{1,80}$'),
  title text not null check (char_length(btrim(title)) between 1 and 120),
  data jsonb not null,
  srcs text[] not null default '{}',
  rev int not null default 1,
  updated_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  unique (user_id, lid)
);
alter table public.ren_projects enable row level security;
drop policy if exists "ren projects own read" on public.ren_projects; create policy "ren projects own read" on public.ren_projects for select to authenticated using (user_id = auth.uid());
drop policy if exists "ren projects own delete" on public.ren_projects; create policy "ren projects own delete" on public.ren_projects for delete to authenticated using (user_id = auth.uid());
revoke all on public.ren_projects from anon; grant select, delete on public.ren_projects to authenticated;   -- saving goes through ren_project_save

-- how many cloud projects an account keeps: members 3, VIP and Creator 25, Storage+ 200, the site owner 1000
create or replace function public.ren_project_limit(uid uuid) returns int language sql stable security definer set search_path = public as $$
  select case when public.is_owner_id(uid) then 1000
    when coalesce((select storage_plus_until from public.profiles where id = uid), '-infinity') > now() then 200
    when public.eff_badge(uid) in ('vip', 'creator') then 25 else 3 end
$$;
revoke execute on function public.ren_project_limit(uuid) from public, anon, authenticated;

-- save: base_rev is the copy you opened (0 for a new one). If the cloud copy has moved on since, 'conflict:<rev>' is raised
-- so the app can ask which to keep; force = true keeps yours. Returns the new revision.
create or replace function public.ren_project_save(p_lid text, p_title text, p_data jsonb, p_srcs text[], base_rev int, force boolean default false) returns int language plpgsql security definer set search_path = public as $$
declare cur public.ren_projects; n int; lim int;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'paused'; end if;
  if pg_column_size(p_data) > 2000000 then raise exception 'too_big'; end if;
  if coalesce(array_length(p_srcs, 1), 0) > 400 then raise exception 'too_big'; end if;
  select * into cur from public.ren_projects where user_id = auth.uid() and lid = p_lid for update;
  if not found then
    lim := public.ren_project_limit(auth.uid()); select count(*) into n from public.ren_projects where user_id = auth.uid();
    if n >= lim then raise exception 'project_limit:%', lim; end if;
    insert into public.ren_projects (lid, title, data, srcs) values (p_lid, btrim(p_title), p_data, coalesce(p_srcs, '{}'));
    return 1;
  end if;
  if not force and cur.rev <> coalesce(base_rev, 0) then raise exception 'conflict:%', cur.rev; end if;
  update public.ren_projects set title = btrim(p_title), data = p_data, srcs = coalesce(p_srcs, '{}'), rev = cur.rev + 1, updated_at = now() where id = cur.id;
  return cur.rev + 1;
end $$;
revoke execute on function public.ren_project_save(text, text, jsonb, text[], int, boolean) from public, anon;
grant execute on function public.ren_project_save(text, text, jsonb, text[], int, boolean) to authenticated;

-- your projects, newest first, without their data (the list is small to fetch), and how many more you can keep
create or replace function public.ren_project_list() returns json language sql stable security definer set search_path = public as $$
  select json_build_object('limit', public.ren_project_limit(auth.uid()), 'items', coalesce((select json_agg(json_build_object('lid', lid, 'title', title, 'rev', rev, 'updated_at', updated_at,
    'clips', jsonb_array_length(coalesce(data->'clips', '[]'::jsonb)), 'srcs', coalesce(array_length(srcs, 1), 0)) order by updated_at desc) from public.ren_projects where user_id = auth.uid()), '[]'::json))
  where auth.uid() is not null
$$;
revoke execute on function public.ren_project_list() from public, anon;
grant execute on function public.ren_project_list() to authenticated;

insert into public.sk_migrations (version, name) values ('0012', 'v3_24_studio') on conflict (version) do nothing;
