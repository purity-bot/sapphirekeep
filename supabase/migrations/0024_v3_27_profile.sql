-- migration 0024 · 3.27 · profile editing: personal details (age, date of birth, sex) with who can see each, usernames once a day
-- 3.27 Profile editing: personal details (age, date of birth, sex), each optional and each shown publicly, to followers only, or to nobody.
-- They live in their own table that only the member can read or write; everyone else sees them through profile_details(), which
-- returns only what that member's settings allow. Members under 18 keep all three private, whatever is asked.

create table if not exists public.profile_private (
  user_id uuid primary key default auth.uid() references auth.users on delete cascade,
  dob date,
  age smallint check (age is null or age between 13 and 120),
  sex text check (sex is null or char_length(sex) between 1 and 30),
  vis jsonb not null default '{"age": "private", "dob": "private", "sex": "private"}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.profile_private enable row level security;
revoke all on public.profile_private from anon;
grant select, insert, update, delete on public.profile_private to authenticated;

drop policy if exists "private details own" on public.profile_private;
create policy "private details own" on public.profile_private for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- checks: a real date, 13 to 120 years old, age agrees with the date, settings are one of the three, under 18 stays private
create or replace function public.profile_private_guard() returns trigger language plpgsql set search_path = '' as $$
declare yrs int; v jsonb; k text;
begin
  new.user_id := coalesce(new.user_id, auth.uid());
  if new.dob is not null then
    if new.dob > current_date then raise exception 'dob_future' using hint = 'The date of birth is in the future.'; end if;
    yrs := extract(year from age(current_date, new.dob))::int;
    if yrs < 13 then raise exception 'too_young' using hint = 'sapphirekeep accounts are for people 13 and older.'; end if;
    if yrs > 120 then raise exception 'dob_unlikely' using hint = 'Check the year.'; end if;
    new.age := yrs;   -- the age always follows the date when there is one
  end if;
  new.sex := nullif(btrim(new.sex), '');
  v := coalesce(new.vis, '{}'::jsonb);
  foreach k in array array['age', 'dob', 'sex'] loop
    if coalesce(v ->> k, 'private') not in ('public', 'followers', 'private') then raise exception 'bad_visibility'; end if;
    v := jsonb_set(v, array[k], to_jsonb(coalesce(v ->> k, 'private')));
  end loop;
  if new.age is not null and new.age < 18 then v := '{"age": "private", "dob": "private", "sex": "private"}'::jsonb; end if;
  new.vis := v - array(select jsonb_object_keys(v) except select unnest(array['age', 'dob', 'sex']));
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists profile_private_guard on public.profile_private;
create trigger profile_private_guard before insert or update on public.profile_private for each row execute function public.profile_private_guard();

-- what a viewer may see of someone's personal details: themselves everything; followers what is "followers" or "public"; anyone what is "public"
create or replace function public.profile_details(uid uuid) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r public.profile_private; me uuid := auth.uid(); fol boolean; out jsonb := '{}'::jsonb; lvl text;
begin
  select * into r from public.profile_private where user_id = uid;
  if not found then return out; end if;
  if me = uid then return jsonb_build_object('age', r.age, 'dob', r.dob, 'sex', r.sex, 'vis', r.vis, 'self', true); end if;
  fol := me is not null and exists (select 1 from public.follows f where f.follower = me and f.followee = uid);
  foreach lvl in array array['age', 'dob', 'sex'] loop
    if (r.vis ->> lvl) = 'public' or ((r.vis ->> lvl) = 'followers' and fol) then   -- an empty field is left out, not shown as blank
      out := out || jsonb_strip_nulls(jsonb_build_object(lvl, case lvl when 'age' then to_jsonb(r.age) when 'dob' then to_jsonb(r.dob) else to_jsonb(r.sex) end));
    end if;
  end loop;
  return out;
end $$;
revoke all on function public.profile_details(uuid) from public;
grant execute on function public.profile_details(uuid) to anon, authenticated;

-- usernames: lowercase letters, numbers, dot and underscore, 3–24 characters (the existing check); a change is allowed once a day
alter table public.profiles add column if not exists handle_at timestamptz;
create or replace function public.handle_guard() returns trigger language plpgsql set search_path = '' as $$
begin
  if new.handle is not null then new.handle := lower(btrim(new.handle)); end if;
  if tg_op = 'UPDATE' and new.handle is distinct from old.handle then
    if current_user in ('authenticated', 'anon') and not public.is_owner() and old.handle_at is not null and old.handle_at > now() - interval '1 day' then
      raise exception 'handle_too_soon' using hint = 'You can change your username once a day.';
    end if;
    new.handle_at := now();
  elsif tg_op = 'UPDATE' and current_user in ('authenticated', 'anon') then new.handle_at := old.handle_at;   -- members can't move the clock; the server can
  elsif tg_op = 'INSERT' then new.handle_at := null;   -- a new account: the username picked at sign-up can be changed straight away
  end if;
  return new;
end $$;
drop trigger if exists handle_guard on public.profiles;
create trigger handle_guard before insert or update on public.profiles for each row execute function public.handle_guard();

insert into public.sk_migrations (version, name) values ('0024', 'v3_27_profile') on conflict (version) do nothing;
