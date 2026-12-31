-- migration 0026 · 3.27.1 · the public Alpha
-- Until now the Alpha build opened only with an invite code. The artist can now open the Alpha to everyone for a while:
--   * alpha_window holds one row: open or not, an optional closing time, an optional number of seats, and the trial length.
--   * alpha_public() tells anyone (signed in or not) whether the public Alpha is open, until when, and how many seats are left.
--     It says nothing about who joined.
--   * alpha_public_set() is the artist's switch (open/close, closing time, seats, trial days). Only the site owner can use it.
--   * alpha_public_join() lets a signed-in member who isn't paused join without a code while the window is open and seats are
--     left. They become an Alpha tester exactly as with a code (same number sequence, same trial, same data-file key), and the
--     join is written in alpha_public_joins so the artist can tell invited and public testers apart.
--   * alpha_public_stats() shows the artist how many joined and the latest joins.
-- Invite codes keep working the same whether the public Alpha is open or closed (alpha_check and alpha_redeem are unchanged).
-- Closing the window stops new joins; everyone who joined keeps their tester status, badge and trial.

create table if not exists public.alpha_window (
  id int primary key default 1 check (id = 1),
  open boolean not null default false,
  closes_at timestamptz,
  seats int check (seats is null or seats between 1 and 100000),
  trial_days int not null default 30 check (trial_days between 1 and 90),
  joined int not null default 0 check (joined >= 0),
  opened_at timestamptz,
  updated_at timestamptz not null default now()
);
insert into public.alpha_window (id) values (1) on conflict (id) do nothing;
alter table public.alpha_window enable row level security;
drop policy if exists "alpha window owner read" on public.alpha_window;
create policy "alpha window owner read" on public.alpha_window for select to authenticated using (public.is_owner());
revoke all on public.alpha_window from anon, authenticated;
grant select on public.alpha_window to authenticated;

create table if not exists public.alpha_public_joins (
  user_id uuid primary key references auth.users on delete cascade,
  joined_at timestamptz not null default now()
);
alter table public.alpha_public_joins enable row level security;
drop policy if exists "alpha public joins owner read" on public.alpha_public_joins;
create policy "alpha public joins owner read" on public.alpha_public_joins for select to authenticated using (public.is_owner());
revoke all on public.alpha_public_joins from anon, authenticated;
grant select on public.alpha_public_joins to authenticated;

-- open right now: switched on, not past its closing time, and a seat left
create or replace function public.alpha_is_public() returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select open and (closes_at is null or closes_at > now()) and (seats is null or joined < seats) from public.alpha_window where id = 1), false)
$$;

create or replace function public.alpha_public() returns json language sql stable security definer set search_path = public as $$
  select json_build_object('open', public.alpha_is_public(), 'closes_at', w.closes_at, 'seats', w.seats,
    'left', case when w.seats is null then null else greatest(0, w.seats - w.joined) end, 'days', w.trial_days,
    'full', w.open and w.seats is not null and w.joined >= w.seats)
  from public.alpha_window w where w.id = 1
$$;

create or replace function public.alpha_public_set(is_open boolean, closes timestamptz, max_seats int, days int) returns json language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  if is_open and closes is not null and closes <= now() then raise exception 'bad_date'; end if;
  if max_seats is not null and (max_seats < 1 or max_seats > 100000) then raise exception 'bad_seats'; end if;
  if days is not null and (days < 1 or days > 90) then raise exception 'bad_days'; end if;
  update public.alpha_window set
    open = coalesce(is_open, false),
    opened_at = case when coalesce(is_open, false) and not open then now() else opened_at end,
    joined = case when coalesce(is_open, false) and not open then 0 else joined end,   -- seats count per opening
    closes_at = case when coalesce(is_open, false) then closes else closes_at end,
    seats = case when coalesce(is_open, false) then max_seats else seats end,
    trial_days = coalesce(days, trial_days),
    updated_at = now()
  where id = 1;
  return public.alpha_public();
end $$;

create or replace function public.alpha_public_join() returns json language plpgsql security definer set search_path = public as $$
declare w public.alpha_window; p public.profiles; k text; no int;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'paused'; end if;
  select * into w from public.alpha_window where id = 1 for update;   -- one join at a time, so the last seat goes once
  if not found or not w.open or (w.closes_at is not null and w.closes_at <= now()) then raise exception 'closed'; end if;
  if w.seats is not null and w.joined >= w.seats then raise exception 'full'; end if;
  select * into p from public.profiles where id = auth.uid();
  if not found then raise exception 'signin'; end if;
  if p.alpha_since is not null then raise exception 'already'; end if;
  no := nextval('public.alpha_no_seq');
  update public.profiles set alpha_since = now(), alpha_until = now() + make_interval(days => w.trial_days), alpha_no = no where id = auth.uid();
  update public.alpha_window set joined = joined + 1, updated_at = now() where id = 1;
  insert into public.alpha_public_joins (user_id) values (auth.uid()) on conflict (user_id) do nothing;
  k := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  insert into public.alpha_keys (user_id, file_key) values (auth.uid(), k) on conflict (user_id) do nothing;
  perform public.dev_notify('alpha', 'A new ALPHA tester', 'Tester #' || no || ' joined through the public Alpha' ||
    case when w.seats is not null then ' (' || (w.joined + 1) || ' of ' || w.seats || ' seats)' else '' end || '.', auth.uid()::text);
  return json_build_object('no', no, 'until', now() + make_interval(days => w.trial_days));
end $$;

create or replace function public.alpha_public_stats() returns json language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  return json_build_object('window', public.alpha_public(), 'total', (select count(*) from public.alpha_public_joins),
    'recent', coalesce((select json_agg(json_build_object('no', p.alpha_no, 'name', p.display_name, 'at', j.joined_at, 'until', p.alpha_until) order by j.joined_at desc)
      from (select * from public.alpha_public_joins order by joined_at desc limit 20) j left join public.profiles p on p.id = j.user_id), '[]'::json));
end $$;

-- ---------- grants ----------
revoke execute on function public.alpha_is_public(), public.alpha_public(), public.alpha_public_set(boolean, timestamptz, int, int),
  public.alpha_public_join(), public.alpha_public_stats() from public, anon;
grant execute on function public.alpha_is_public(), public.alpha_public() to anon, authenticated;
grant execute on function public.alpha_public_set(boolean, timestamptz, int, int), public.alpha_public_join(), public.alpha_public_stats() to authenticated;

insert into public.sk_migrations (version, name) values ('0026', 'v3_27_1_public_alpha') on conflict (version) do nothing;
