-- ============================================================================
-- migration 0014 · 3.24 · ALPHA testers
-- The site owner makes one-time invite codes (each prints on a QR crown calling card). Opening one, signed in, makes the
-- account an ALPHA tester: the badge for good, a month's trial of every paid feature, and for good after it: the headphone
-- modes, Studio + and sound-mode downloads. A code works once ("ejects" when it's used) and expires if nobody uses it.
-- Each tester gets a number and a key for their encrypted data file (only they can read the key). Safe to run again.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

alter table public.profiles add column if not exists alpha_since timestamptz;
alter table public.profiles add column if not exists alpha_until timestamptz;
alter table public.profiles add column if not exists alpha_no int;
create sequence if not exists public.alpha_no_seq start 1;
-- the data file's key: one per tester, readable only by them
create table if not exists public.alpha_keys (user_id uuid primary key references auth.users on delete cascade, file_key text not null check (file_key ~ '^[0-9a-f]{64}$'));
alter table public.alpha_keys enable row level security;
drop policy if exists "alpha key own read" on public.alpha_keys; create policy "alpha key own read" on public.alpha_keys for select to authenticated using (user_id = auth.uid());
revoke all on public.alpha_keys from anon; grant select on public.alpha_keys to authenticated;
-- the codes: only their SHA-256 is kept, so a database copy can't be used to redeem them
create table if not exists public.alpha_codes (
  code_hash text primary key check (code_hash ~ '^[0-9a-f]{64}$'),
  label text not null default '' check (char_length(label) <= 60),
  trial_days int not null default 30 check (trial_days between 1 and 90),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  status text not null default 'open' check (status in ('open', 'used', 'revoked')),
  used_by uuid references auth.users on delete set null,
  used_at timestamptz
);
alter table public.alpha_codes enable row level security;
drop policy if exists "alpha codes owner read" on public.alpha_codes; create policy "alpha codes owner read" on public.alpha_codes for select to authenticated using (public.is_owner());
revoke all on public.alpha_codes from anon; grant select on public.alpha_codes to authenticated;

create or replace function public.alpha_active(uid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select alpha_until > now() from public.profiles where id = uid), false)
$$;
create or replace function public.alpha_ever(uid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select alpha_since is not null from public.profiles where id = uid), false)
$$;
revoke execute on function public.alpha_active(uuid), public.alpha_ever(uuid) from public, anon, authenticated;

-- during the trial a tester has what the paid tiers have (owner tools stay the owner's)
create or replace function public.has_badge(need text) returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and (public.badge_rank(public.eff_badge(auth.uid())) >= public.badge_rank(need) or public.alpha_active(auth.uid()))
$$;
-- for good: sound-mode downloads
create or replace function public.sound_dl_ok(uid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select uid is not null and (public.is_owner_id(uid) or public.eff_badge(uid) in ('critic', 'creator', 'vip') or public.alpha_ever(uid))
$$;
revoke execute on function public.sound_dl_ok(uuid) from public, anon, authenticated;
-- for good: the headphone modes (their voicing comes from the server)
create or replace function public.hp_voicing() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v jsonb := $hp${"match":{"8d":[2.4,2.4,2.4,2.4,2.4],"shd":[0,-0.51,-0.51,-0.7,-1.65],"shdb":[0,1.36,2.93,4.38,5.52],"profile":[0,0,0,0,0]},"e8":{"xover":120,"mono":0.6,"lmF":320,"lmQ":0.6,"lmDb":-2,"hiF":7000,"hiDb":3,"room":0.35},"shd":{"t0":14,"t0b":8,"r0":1,"r0b":3,"a0":0.01,"a0p":0.035,"t1":15,"r1":0.8,"a1":0.008,"a1p":0.02,"t2":10,"t2f":16,"r2":1.5,"r2f":3,"a2":0.0015,"t3":18,"r3":1.2,"a3":0.002,"pres":0.5,"air":6,"room":0.3,"spring":0.28,"sat":0.6},"shdb":{"t0":20,"r0":2,"a0":0.02,"a0p":0.05,"t1":14,"r1":0.5,"a1":0.015,"t2":16,"t2m":8,"r2":1,"r2m":2,"a2":0.002,"t3":14,"t3h":6,"r3":0.3,"r3h":1,"a3":0.003,"tex":4,"texBase":0.3,"sat":0.5}}$hp$::jsonb;
begin
  if public.has_badge('critic') or public.alpha_ever(auth.uid()) then return v; end if;
  return jsonb_build_object('only', '8d', 'e8', v->'e8',
    'match', jsonb_build_object('8d', v->'match'->'8d', 'shd', '[0,0,0,0,0]'::jsonb, 'shdb', '[0,0,0,0,0]'::jsonb, 'profile', '[0,0,0,0,0]'::jsonb),
    'shd', (select jsonb_object_agg(k, 0) from jsonb_object_keys(v->'shd') k), 'shdb', (select jsonb_object_agg(k, 0) from jsonb_object_keys(v->'shdb') k));
end $$;
grant execute on function public.hp_voicing() to anon, authenticated;
-- cloud projects: testers keep the paid allowance during the trial
create or replace function public.ren_project_limit(uid uuid) returns int language sql stable security definer set search_path = public as $$
  select case when public.is_owner_id(uid) then 1000
    when coalesce((select storage_plus_until from public.profiles where id = uid), '-infinity') > now() then 200
    when public.eff_badge(uid) in ('vip', 'creator') or public.alpha_active(uid) then 25 else 3 end
$$;
revoke execute on function public.ren_project_limit(uuid) from public, anon, authenticated;

-- the owner makes codes; they're shown once and only their hashes are kept
create or replace function public.alpha_make(n int, lbl text, days int, valid_days int) returns json language plpgsql security definer set search_path = public as $$
declare out text[] := '{}'; c text; i int;
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  if n < 1 or n > 50 then raise exception 'count'; end if;
  for i in 1..n loop
    c := 'ALPHA-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 4)) || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 4)) || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 4));
    insert into public.alpha_codes (code_hash, label, trial_days, expires_at) values (encode(sha256(convert_to(c, 'UTF8')), 'hex'), coalesce(btrim(lbl), ''), greatest(1, least(90, coalesce(days, 30))), now() + make_interval(days => greatest(1, least(365, coalesce(valid_days, 30)))));
    out := out || c;
  end loop;
  return to_json(out);
end $$;
-- a tester opens their code: once, signed in, before it expires; then the code is used up
create or replace function public.alpha_redeem(code text) returns json language plpgsql security definer set search_path = public as $$
declare r public.alpha_codes; p public.profiles; k text; no int;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'paused'; end if;
  select * into r from public.alpha_codes where code_hash = encode(sha256(convert_to(upper(btrim(code)), 'UTF8')), 'hex') for update;
  if not found then raise exception 'no_code'; end if;
  if r.status = 'used' then raise exception 'used'; end if;
  if r.status = 'revoked' then raise exception 'revoked'; end if;
  if r.expires_at < now() then raise exception 'expired'; end if;
  select * into p from public.profiles where id = auth.uid();
  if p.alpha_since is not null then raise exception 'already'; end if;
  no := nextval('public.alpha_no_seq');
  update public.profiles set alpha_since = now(), alpha_until = now() + make_interval(days => r.trial_days), alpha_no = no where id = auth.uid();
  update public.alpha_codes set status = 'used', used_by = auth.uid(), used_at = now() where code_hash = r.code_hash;
  k := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  insert into public.alpha_keys (user_id, file_key) values (auth.uid(), k) on conflict (user_id) do nothing;
  perform public.dev_notify('alpha', 'A new ALPHA tester', 'Tester #' || no || ' joined with a code' || case when r.label <> '' then ' (' || r.label || ')' else '' end || '.', auth.uid()::text);
  return json_build_object('no', no, 'until', now() + make_interval(days => r.trial_days));
end $$;
create or replace function public.alpha_status() returns json language sql stable security definer set search_path = public as $$
  select json_build_object('since', p.alpha_since, 'until', p.alpha_until, 'no', p.alpha_no, 'active', p.alpha_until > now(), 'key', (select file_key from public.alpha_keys where user_id = p.id))
  from public.profiles p where p.id = auth.uid() and p.alpha_since is not null
$$;
create or replace function public.alpha_codes_list() returns json language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  return coalesce((select json_agg(json_build_object('hash', c.code_hash, 'label', c.label, 'days', c.trial_days, 'status', case when c.status = 'open' and c.expires_at < now() then 'expired' else c.status end,
    'created_at', c.created_at, 'expires_at', c.expires_at, 'used_at', c.used_at, 'by', p.display_name, 'no', p.alpha_no, 'until', p.alpha_until) order by c.created_at desc)
    from public.alpha_codes c left join public.profiles p on p.id = c.used_by), '[]'::json);
end $$;
create or replace function public.alpha_revoke(h text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  update public.alpha_codes set status = 'revoked' where code_hash = h and status = 'open'; if not found then raise exception 'not_open'; end if;
end $$;
revoke execute on function public.alpha_make(int, text, int, int), public.alpha_redeem(text), public.alpha_status(), public.alpha_codes_list(), public.alpha_revoke(text) from public, anon;
grant execute on function public.alpha_make(int, text, int, int), public.alpha_redeem(text), public.alpha_status(), public.alpha_codes_list(), public.alpha_revoke(text) to authenticated;
-- the tester number and dates can't be written by the person (the profiles guard keeps them server-only)
create or replace function public.alpha_guard() returns trigger language plpgsql as $$
begin
  if current_user in ('authenticated', 'anon') and (new.alpha_since is distinct from old.alpha_since or new.alpha_until is distinct from old.alpha_until or new.alpha_no is distinct from old.alpha_no) then raise exception 'alpha fields are set by the server'; end if;
  return new;
end $$;
drop trigger if exists alpha_guard on public.profiles; create trigger alpha_guard before update on public.profiles for each row execute function public.alpha_guard();

insert into public.sk_migrations (version, name) values ('0014', 'v3_24_alpha') on conflict (version) do nothing;
