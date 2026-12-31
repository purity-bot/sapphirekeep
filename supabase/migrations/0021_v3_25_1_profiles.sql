-- migration 0021 · 3.25.1 · every account gets its profile the moment it is made
-- Until now a profile row was made when a member picked a display name, or by the server functions that need one (IQ, badges,
-- payments, Creator approval). Three did not make it: joining Alpha with an invite code (the trial was not recorded), a remix
-- win and a resale flag. Now each new account gets a profile named "Listener" at once (the server already uses "Listener" as the
-- placeholder, and the app asks for a real name), and accounts made before this get theirs now.
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());

create or replace function public.profile_for_new_user() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id, display_name) values (new.id, 'Listener') on conflict (id) do nothing;
  return new;
end $$;
revoke all on function public.profile_for_new_user() from public, anon, authenticated;

drop trigger if exists profile_for_new_user on auth.users;
create trigger profile_for_new_user after insert on auth.users for each row execute function public.profile_for_new_user();

insert into public.profiles (id, display_name)
  select u.id, 'Listener' from auth.users u where not exists (select 1 from public.profiles p where p.id = u.id)
  on conflict (id) do nothing;

insert into public.sk_migrations (version, name) values ('0021', 'v3_25_1_profiles') on conflict (version) do nothing;
