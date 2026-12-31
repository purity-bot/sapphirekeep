-- migration 0022 · 3.25.3 · stronger defences, and opt-in learning for everyone
-- 1. Comments can't be flooded: up to 6 a minute and 60 an hour per member, and the same clean text isn't accepted twice
--    in 10 minutes (the artist is exempt; repeated insults still go through moderation).
-- 2. Realtime rooms are private: only the host of a listening party can send its playback and status; listeners can react
--    (members in good standing) and be counted; live comment updates stay readable by anyone; the artist's Dev tools
--    notifications only by the artist. (Turn off "Allow public access" in Supabase → Realtime → Settings to require this.)
-- 3. The stems bucket takes only the app's encrypted files.
-- 4. "Help Sapphire learn": off until a member turns it on. While it's on, the numbers Sapphire learned from them (song tuning,
--    never audio or listening history) count towards community averages; the server only ever returns averages built from
--    at least 3 members, never anyone's own numbers, and turning it off takes them out at once.
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());

-- ---------- 1. comment flood limits ----------
create or replace function public.comments_a_rate() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if public.is_owner_id(new.user_id) then return new; end if;
  if not public.can_post() then return new; end if;   -- banned, suspended or paused: the row rules refuse it with the right reason
  if (select count(*) from public.comments c where c.user_id = new.user_id and c.created_at > now() - interval '1 minute') >= 6 then
    raise exception 'rate_limit' using hint = 'Slow down a little: up to 6 comments a minute.'; end if;
  if (select count(*) from public.comments c where c.user_id = new.user_id and c.created_at > now() - interval '1 hour') >= 60 then
    raise exception 'rate_limit' using hint = 'That’s a lot of comments: up to 60 an hour.'; end if;
  return new;
end $$;
revoke all on function public.comments_a_rate() from public, anon, authenticated;
drop trigger if exists comments_a_rate on public.comments;
create trigger comments_a_rate before insert on public.comments for each row execute function public.comments_a_rate();
-- the same clean text twice in 10 minutes is refused; this runs after the moderation check (triggers fire by name), so a
-- repeated insult still climbs the moderation ladder instead of being turned away
create or replace function public.comments_z_dupe() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.flag = 'green' and not new.hidden and not public.is_owner_id(new.user_id)
     and exists (select 1 from public.comments c where c.user_id = new.user_id and c.body = new.body and c.created_at > now() - interval '10 minutes') then
    raise exception 'duplicate' using hint = 'You just posted that.'; end if;
  return new;
end $$;
revoke all on function public.comments_z_dupe() from public, anon, authenticated;
drop trigger if exists comments_z_dupe on public.comments;
create trigger comments_z_dupe before insert on public.comments for each row execute function public.comments_z_dupe();
create index if not exists comments_user_time_idx on public.comments (user_id, created_at desc);

-- ---------- 2. private realtime rooms ----------
create or replace function public.rt_can(t text, ext text, act text) returns boolean language plpgsql stable security definer set search_path = '' as $$
declare m text[]; p public.parties;
begin
  if t is null or act not in ('read', 'send') then return false; end if;
  if t ~ '^cm-[A-Za-z0-9_-]{1,200}$' then return act = 'read'; end if;                        -- live comment updates
  if t ~ '^devnotes-[a-z0-9]{1,20}$' then return act = 'read' and public.is_owner(); end if;   -- the artist's notifications
  m := regexp_match(t, '^party:([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}):(host|crowd)$');
  if m is null then return false; end if;
  select * into p from public.parties where id = m[1]::uuid;
  if not found or p.status in ('ended', 'cancelled') then return false; end if;
  if act = 'read' then return true; end if;
  if m[2] = 'host' then return ext = 'broadcast' and auth.uid() is not null and auth.uid() = p.host; end if;
  if ext = 'presence' then return true; end if;                                               -- the listener count
  return ext = 'broadcast' and auth.uid() is not null and public.can_post();                  -- reactions
end $$;
revoke all on function public.rt_can(text, text, text) from public;
grant execute on function public.rt_can(text, text, text) to anon, authenticated;
do $$ begin
  if to_regclass('realtime.messages') is not null then
    execute 'drop policy if exists "sk realtime read" on realtime.messages';
    execute $p$create policy "sk realtime read" on realtime.messages for select to anon, authenticated using (public.rt_can((select realtime.topic()), extension, 'read'))$p$;
    execute 'drop policy if exists "sk realtime send" on realtime.messages';
    execute $p$create policy "sk realtime send" on realtime.messages for insert to anon, authenticated with check (public.rt_can((select realtime.topic()), extension, 'send'))$p$;
  end if;
end $$;

-- ---------- 3. stems: encrypted files only ----------
do $$ begin if to_regclass('storage.buckets') is not null then update storage.buckets set allowed_mime_types = array['application/octet-stream'] where id = 'stems'; end if; end $$;

-- ---------- 4. "Help Sapphire learn" (opt-in) ----------
alter table public.profiles add column if not exists learn_share boolean not null default false;
alter table public.profiles add column if not exists learn_share_at timestamptz;
alter table public.profiles add column if not exists learn_share_ver smallint;
-- members change it only through learn_share_set (which records when, and which notice they saw)
create or replace function public.profiles_guard() returns trigger language plpgsql set search_path = public as $$
begin
  if current_user in ('authenticated', 'anon') and not public.is_owner() then
    if tg_op = 'INSERT' then new.iq := 1; new.badge := 'none'; new.badge_until := null; new.vinyl := null; new.theme_url := null; new.creator := false; new.storage_plus_until := null;
      new.learn_share := false; new.learn_share_at := null; new.learn_share_ver := null;
    else
      new.iq := old.iq; new.badge := old.badge; new.badge_until := old.badge_until; new.creator := old.creator; new.storage_plus_until := old.storage_plus_until;
      new := jsonb_populate_record(new, jsonb_build_object('resale_flags', to_jsonb(old) -> 'resale_flags'));   -- resale flags are the server's to set
      new.learn_share := old.learn_share; new.learn_share_at := old.learn_share_at; new.learn_share_ver := old.learn_share_ver;   -- 3.25.3: consent only via learn_share_set
      if old.iq < public.master_at() then new.vinyl := old.vinyl; end if;
      if old.iq < public.master_at() and not (old.badge = 'vip' and coalesce(old.badge_until > now(), true)) then new.theme_url := old.theme_url; end if;
    end if;
  end if;
  if new.badge not in ('none', 'critic', 'creator', 'vip') then raise exception 'bad_badge'; end if;
  if new.vinyl is not null and new.vinyl not in ('liquid-black', 'liquid-white', 'smoke', 'royal-ore', 'platinum', 'diamond', 'onyx', 'bw-metal', 'inverted-heaven', 'aurora', 'molten-gold', 'midnight-sapphire', 'rose-quartz', 'obsidian-flame') then raise exception 'bad_vinyl'; end if;
  if new.theme_url is not null and (new.theme_url !~* '^https://[^\s"<>#]+\.(wav|mp3)(\?[^\s"<>#]*)?(#[a-z0-9=&.%_-]*)?$' or char_length(new.theme_url) > 1200) then raise exception 'theme_must_be_wav' using hint = 'Use a WAV or MP3 file.'; end if;
  return new;
end $$;
create or replace function public.learn_share_set(turn_on boolean, ver int) returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if turn_on is null or ver is null or ver < 1 or ver > 999 then raise exception 'bad_input'; end if;
  insert into public.profiles (id, display_name) values (auth.uid(), 'Listener') on conflict (id) do nothing;
  update public.profiles set learn_share = turn_on, learn_share_at = now(), learn_share_ver = ver where id = auth.uid();
  return jsonb_build_object('on', turn_on, 'at', now(), 'ver', ver);
end $$;
revoke all on function public.learn_share_set(boolean, int) from public, anon;
grant execute on function public.learn_share_set(boolean, int) to authenticated;
-- community averages: per song and sound mode, the four tuning numbers, only where at least 3 members who opted in (and
-- aren't banned or suspended) have their own; nobody's own numbers ever leave the server
create or replace function public.learn_pool() returns jsonb language sql stable security definer set search_path = '' as $$
  with src as (
    select l.data -> 'sk.learn' as d from public.sapphire_learn l join public.profiles p on p.id = l.user_id
    where p.learn_share and jsonb_typeof(l.data -> 'sk.learn') = 'object'
      and not exists (select 1 from public.user_status s where s.user_id = l.user_id and (s.banned or s.suspended))
  ), kv as (
    select e.key as k, f.key as f, (f.value #>> '{}')::numeric as v
    from src, jsonb_each(src.d) e, jsonb_each(case when jsonb_typeof(e.value) = 'object' then e.value else '{}'::jsonb end) f
    where f.key in ('g', 'lo', 'pres', 'hi') and jsonb_typeof(f.value) = 'number' and char_length(e.key) <= 200
  ), agg as (
    select k, f, avg(v) as a, count(*) as n from kv group by k, f having count(*) >= 3
  ), per as (
    select k, jsonb_object_agg(f, round(a, 3)) || jsonb_build_object('n', min(n)) as o from agg group by k order by min(n) desc, k limit 2000
  )
  select coalesce(jsonb_object_agg(k, o), '{}'::jsonb) from per
$$;
revoke all on function public.learn_pool() from public, anon;
grant execute on function public.learn_pool() to authenticated;

insert into public.sk_migrations (version, name) values ('0022', 'v3_25_3_security') on conflict (version) do nothing;
