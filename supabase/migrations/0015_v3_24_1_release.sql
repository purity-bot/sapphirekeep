-- migration 0015 · 3.24.1 · Alpha: the trial countdown and the release gate
-- After an Alpha trial ends, the Alpha build clears itself and stays locked in that browser until a newer release is live:
-- the next Alpha round, a beta, or public access. The artist says which release is live here; every build can read it.
-- Each tester also remembers which Alpha round they joined in, so a newer round's build doesn't lock them out again.

-- the release that is live now (one row)
create table if not exists public.release_state (
  id int primary key default 1 check (id = 1),
  channel text not null default 'alpha' check (channel in ('alpha', 'beta', 'public')),
  alpha_gen int not null default 1 check (alpha_gen between 1 and 999),
  url text not null default '' check (url = '' or (url ~ '^https://[^[:space:]"<>]{3,}$' and char_length(url) <= 508)),
  message text not null default '' check (char_length(message) <= 280),
  updated_at timestamptz not null default now()
);
insert into public.release_state (id) values (1) on conflict (id) do nothing;
alter table public.release_state enable row level security;
drop policy if exists release_read on public.release_state;
create policy release_read on public.release_state for select using (true);   -- anyone, signed in or not: a locked build asks before anyone can sign in
revoke insert, update, delete on public.release_state from anon, authenticated;

create or replace function public.release_status() returns json language sql stable security definer set search_path = public as $$
  select json_build_object('channel', channel, 'alpha_gen', alpha_gen, 'url', url, 'message', message, 'updated_at', updated_at) from public.release_state where id = 1
$$;
create or replace function public.release_set(ch text, gen int, link text, msg text) returns json language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  if ch not in ('alpha', 'beta', 'public') then raise exception 'bad_channel'; end if;
  update public.release_state set channel = ch, alpha_gen = greatest(1, least(999, coalesce(gen, 1))), url = coalesce(btrim(link), ''), message = left(coalesce(btrim(msg), ''), 280), updated_at = now() where id = 1;
  return public.release_status();
end $$;
revoke execute on function public.release_set(text, int, text, text) from public, anon;
grant execute on function public.release_status() to anon, authenticated;
grant execute on function public.release_set(text, int, text, text) to authenticated;

-- the Alpha round each tester joined in
alter table public.profiles add column if not exists alpha_gen int;

-- redeeming a code now records the round, and the artist's notification says "Alpha"
create or replace function public.alpha_redeem(code text) returns json language plpgsql security definer set search_path = public as $$
declare r public.alpha_codes; p public.profiles; k text; no int; g int;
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
  select alpha_gen into g from public.release_state where id = 1;
  update public.profiles set alpha_since = now(), alpha_until = now() + make_interval(days => r.trial_days), alpha_no = no, alpha_gen = coalesce(g, 1) where id = auth.uid();
  update public.alpha_codes set status = 'used', used_by = auth.uid(), used_at = now() where code_hash = r.code_hash;
  k := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  insert into public.alpha_keys (user_id, file_key) values (auth.uid(), k) on conflict (user_id) do nothing;
  perform public.dev_notify('alpha', 'A new Alpha tester', 'Tester #' || no || ' joined with a code' || case when r.label <> '' then ' (' || r.label || ')' else '' end || '.', auth.uid()::text);
  return json_build_object('no', no, 'until', now() + make_interval(days => r.trial_days), 'gen', coalesce(g, 1));
end $$;
create or replace function public.alpha_status() returns json language sql stable security definer set search_path = public as $$
  select json_build_object('since', p.alpha_since, 'until', p.alpha_until, 'no', p.alpha_no, 'gen', coalesce(p.alpha_gen, 1), 'active', p.alpha_until > now(), 'key', (select file_key from public.alpha_keys where user_id = p.id))
  from public.profiles p where p.id = auth.uid() and p.alpha_since is not null
$$;
revoke execute on function public.alpha_redeem(text), public.alpha_status() from public, anon;
grant execute on function public.alpha_redeem(text), public.alpha_status() to authenticated;

-- the round, like the tester number and dates, is the server's to set
create or replace function public.alpha_guard() returns trigger language plpgsql as $$
begin
  if current_user in ('authenticated', 'anon') and (new.alpha_since is distinct from old.alpha_since or new.alpha_until is distinct from old.alpha_until or new.alpha_no is distinct from old.alpha_no or new.alpha_gen is distinct from old.alpha_gen) then raise exception 'alpha fields are set by the server'; end if;
  return new;
end $$;

insert into public.sk_migrations (version, name) values ('0015', 'v3_24_1_release') on conflict (version) do nothing;
