-- migration 0025 · 3.27 · Admins: the Admin badge, the Admin menu's powers, their benefits and safeguards
-- 3.27 Admins. The artist gives the Admin badge (a black stamp with a white pitchfork) to people they trust to help run the site.
-- What an Admin can do, each through a function below that checks "the artist, or an Admin in good standing":
--   comments: hide and restore, pin up to 3 to the top of a conversation, lock a conversation;
--   members: pause someone for up to 24 hours (longer pauses go to the artist to approve), lift a pause, look up a member's public
--     profile and moderation history, leave the artist a private note;
--   members' projects, stories, merch and community tracks: hide and restore;
--   listening parties: mute someone, remove someone (their messages are hidden too), end a party (never the artist's own);
--   remixes: take an entry that breaks the rules out of the contest (judging stays the artist's);
--   lyric help: decline or mark suggestions as spam, or recommend one to the artist (only the artist changes the lyrics);
--   feedback: read it and mark it seen or done; payments: see the badge payments waiting, read only, no emails or Stripe ids;
--   send anything to the artist.
-- Safeguards: an Admin can never act on the artist or on another Admin; each power has a daily limit; every action is logged with
-- what it changed, and can be undone (by the Admin within a day, by the artist any time); a paused, suspended or banned Admin has no
-- powers; money, prices, refunds, badges, IQ, the site's design and settings, the database, bans, account deletion and anyone's
-- private details (personal details, Relay mail, emails) stay the artist's alone.
-- Benefits while someone holds the badge: VIP listening features, 2 GB more cloud space, the Admin tag next to their name.
-- Safe to run more than once.

-- ---------- the badge ----------
alter table public.profiles add column if not exists admin_at timestamptz;

-- members can't give themselves the badge or move its date; a new account never starts with it
create or replace function public.admin_guard() returns trigger language plpgsql set search_path = '' as $$
begin
  if current_user in ('authenticated', 'anon') and not public.is_owner() then
    if tg_op = 'INSERT' then new.admin_at := null; else new.admin_at := old.admin_at; end if;
  end if;
  return new;
end $$;
drop trigger if exists admin_guard on public.profiles;
create trigger admin_guard before insert or update on public.profiles for each row execute function public.admin_guard();

-- an Admin in good standing: holds the badge and isn't banned, suspended or paused
create or replace function public.is_admin_id(uid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select uid is not null and exists (select 1 from public.profiles p where p.id = uid and p.admin_at is not null)
     and not exists (select 1 from public.user_status s where s.user_id = uid and (s.banned or s.suspended or (s.timeout_until is not null and s.timeout_until > now())))
$$;
create or replace function public.is_admin() returns boolean language sql stable security definer set search_path = public as $$ select public.is_admin_id(auth.uid()) $$;
create or replace function public.is_staff() returns boolean language sql stable security definer set search_path = public as $$ select public.is_owner() or public.is_admin() $$;

-- the artist gives or takes back the badge; the member hears about it, and the moderation log keeps a line
create or replace function public.admin_set(uid uuid, give boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  if uid is null or public.is_owner_id(uid) then raise exception 'bad_user' using hint = 'The site owner already has every power.'; end if;
  insert into public.profiles (id, display_name) values (uid, 'Listener') on conflict (id) do nothing;
  if give then
    update public.profiles set admin_at = coalesce(admin_at, now()) where id = uid;
    insert into public.user_notifications (user_id, kind, title, body, link) values (uid, 'system', 'You’re an Admin', 'The artist gave you the Admin badge. Thank you for helping run sapphirekeep. Your Admin menu is under the pitchfork at the top of the page.', '#/admin');
  else
    update public.profiles set admin_at = null where id = uid;
  end if;
  insert into public.moderation_log (user_id, action, why) values (uid, 'badge', case when give then 'Admin badge given' else 'Admin badge taken back' end);
end $$;

-- ---------- the record of everything Admins do, with what each action changed (so it can be undone) ----------
create table if not exists public.admin_actions (
  id bigserial primary key, admin_id uuid references auth.users on delete set null, action text not null,
  target_user uuid references auth.users on delete set null, ref text check (ref is null or char_length(ref) <= 200),
  why text check (why is null or char_length(why) <= 300), undo jsonb, undone_at timestamptz, undone_by uuid,
  created_at timestamptz not null default now()
);
create index if not exists admin_actions_by on public.admin_actions (admin_id, created_at desc);
create index if not exists admin_actions_day on public.admin_actions (admin_id, action, created_at);
alter table public.admin_actions enable row level security;
drop policy if exists "admins see their own actions, the artist sees all" on public.admin_actions;
create policy "admins see their own actions, the artist sees all" on public.admin_actions for select to authenticated using (admin_id = (select auth.uid()) or (select public.is_owner()));
revoke all on public.admin_actions from anon; grant select on public.admin_actions to authenticated;

-- how many of each action an Admin may take in a day (the artist has no limit)
create or replace function public.admin_limit(a text) returns int language sql immutable set search_path = '' as $$
  select case a when 'comment_hide' then 200 when 'comment_restore' then 200 when 'comment_pin' then 50 when 'thread_lock' then 30
    when 'timeout' then 50 when 'timeout_clear' then 50 when 'item_hide' then 100 when 'party' then 100 when 'party_end' then 10
    when 'remix_flag' then 30 when 'lyric' then 200 when 'feedback' then 300 when 'note' then 100 when 'escalate' then 50 else 100 end
$$;
-- the limit is shared by related actions (pausing and asking for a longer pause, muting and removing at a party)
create or replace function public.admin_family(a text) returns text language sql immutable set search_path = '' as $$
  select case when a in ('timeout', 'timeout_request') then 'timeout' when a in ('party_mute', 'party_remove', 'party_unmute') then 'party'
    when a in ('comment_pin', 'comment_unpin') then 'comment_pin' when a in ('thread_lock', 'thread_unlock') then 'thread_lock'
    when a in ('item_hide', 'item_restore') then 'item_hide' when a in ('lyric_decline', 'lyric_spam', 'lyric_recommend') then 'lyric' else a end
$$;
create or replace function public.admin_log(a text, tgt uuid, r text, w text, u jsonb) returns bigint language plpgsql security definer set search_path = public as $$
declare fam text := public.admin_family(a); n int; aid bigint;
begin
  if not public.is_owner() then
    select count(*) into n from public.admin_actions x where x.admin_id = auth.uid() and public.admin_family(x.action) = fam and x.created_at > now() - interval '1 day';
    if n >= public.admin_limit(fam) then raise exception 'admin_limit' using hint = 'That’s the most an Admin can do in a day (' || public.admin_limit(fam) || '). The artist can do more.'; end if;
  end if;
  insert into public.admin_actions (admin_id, action, target_user, ref, why, undo) values (auth.uid(), a, tgt, left(r, 200), nullif(left(btrim(coalesce(w, '')), 300), ''), u) returning id into aid;
  return aid;
end $$;
revoke execute on function public.admin_log(text, uuid, text, text, jsonb) from public, anon, authenticated;

-- who an Admin may act on: never the artist, never another Admin (the artist may act on anyone)
create or replace function public.admin_target_ok(uid uuid) returns void language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  if uid is not null and public.is_owner_id(uid) and not public.is_owner() then raise exception 'protected_artist' using hint = 'Admins can’t act on the artist.'; end if;
  if uid is not null and not public.is_owner() and exists (select 1 from public.profiles p where p.id = uid and p.admin_at is not null) then raise exception 'protected_admin' using hint = 'Admins can’t act on another Admin. Send it to the artist.'; end if;
end $$;
revoke execute on function public.admin_target_ok(uuid) from public, anon, authenticated;

-- ---------- comments: hide and restore, pin, lock a conversation ----------
alter table public.comments add column if not exists pinned_at timestamptz;
alter table public.comments add column if not exists pinned_by uuid references auth.users on delete set null;
create table if not exists public.comment_locks (
  track_key text primary key check (char_length(track_key) between 1 and 200), locked_by uuid references auth.users on delete set null,
  why text check (why is null or char_length(why) <= 300), created_at timestamptz not null default now()
);
alter table public.comment_locks enable row level security;
drop policy if exists "anyone sees which conversations are locked" on public.comment_locks;
create policy "anyone sees which conversations are locked" on public.comment_locks for select using (true);
grant select on public.comment_locks to anon, authenticated;

-- listening parties: who is muted, and until when (removing someone mutes them for the rest of the party)
create table if not exists public.party_mutes (
  party_id uuid not null references public.parties on delete cascade, user_id uuid not null references auth.users on delete cascade,
  until timestamptz not null, removed boolean not null default false, by_user uuid references auth.users on delete set null,
  created_at timestamptz not null default now(), primary key (party_id, user_id)
);
alter table public.party_mutes enable row level security;
drop policy if exists "the muted person, the host and staff see mutes" on public.party_mutes;
create policy "the muted person, the host and staff see mutes" on public.party_mutes for select to authenticated using (user_id = (select auth.uid()) or (select public.is_staff())
  or exists (select 1 from public.parties p where p.id = party_id and p.host = (select auth.uid())));
revoke all on public.party_mutes from anon; grant select on public.party_mutes to authenticated;

-- a new comment: members can't pin their own, can't write in a locked conversation, can't chat in a party they're muted in
create or replace function public.comments_staff_check() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff() then
    new.pinned_at := null; new.pinned_by := null;
    if exists (select 1 from public.comment_locks l where l.track_key = new.track_key) then raise exception 'thread_locked' using hint = 'This conversation is locked.'; end if;
    if new.track_key ~ '^party-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       and exists (select 1 from public.party_mutes m where m.party_id = substring(new.track_key from 7)::uuid and m.user_id = new.user_id and m.until > now()) then
      raise exception 'party_muted' using hint = 'You’re muted in this party.';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists comments_zz_staff on public.comments;
create trigger comments_zz_staff before insert on public.comments for each row execute function public.comments_staff_check();
revoke execute on function public.comments_staff_check() from public, anon, authenticated;

create or replace function public.admin_comment_hide(cid uuid, hide boolean, why text) returns void language plpgsql security definer set search_path = public as $$
declare c public.comments;
begin
  select * into c from public.comments where id = cid; if not found then raise exception 'not_found'; end if;
  perform public.admin_target_ok(c.user_id);
  if c.hidden = hide then return; end if;
  perform public.admin_log(case when hide then 'comment_hide' else 'comment_restore' end, c.user_id, cid::text, why, jsonb_build_object('hidden', c.hidden, 'action', c.action));
  update public.comments set hidden = hide, action = case when hide then 'removed' else 'restored' end where id = cid;
  insert into public.moderation_log (user_id, comment_id, action, why) values (c.user_id, cid, case when hide then 'admin_hide' else 'admin_restore' end, 'By an Admin' || coalesce(': ' || nullif(btrim(left(why, 200)), ''), ''));
end $$;

create or replace function public.admin_comment_pin(cid uuid, pin boolean) returns void language plpgsql security definer set search_path = public as $$
declare c public.comments;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  select * into c from public.comments where id = cid; if not found then raise exception 'not_found'; end if;
  if pin and (c.parent_id is not null or c.hidden) then raise exception 'cant_pin' using hint = 'Only a visible comment that starts a conversation can be pinned.'; end if;
  if (c.pinned_at is not null) = pin then return; end if;
  if pin and (select count(*) from public.comments x where x.track_key = c.track_key and x.pinned_at is not null) >= 3 then raise exception 'pin_limit' using hint = 'Up to 3 pinned comments in a conversation.'; end if;
  perform public.admin_log(case when pin then 'comment_pin' else 'comment_unpin' end, c.user_id, cid::text, null, jsonb_build_object('pinned_at', c.pinned_at, 'pinned_by', c.pinned_by));
  update public.comments set pinned_at = case when pin then now() end, pinned_by = case when pin then auth.uid() end where id = cid;
end $$;

create or replace function public.admin_thread_lock(tk text, lock boolean, why text) returns void language plpgsql security definer set search_path = public as $$
declare was boolean;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  if tk is null or char_length(tk) not between 1 and 200 then raise exception 'bad_key'; end if;
  was := exists (select 1 from public.comment_locks where track_key = tk); if was = lock then return; end if;
  perform public.admin_log(case when lock then 'thread_lock' else 'thread_unlock' end, null, tk, why, jsonb_build_object('locked', was));
  if lock then insert into public.comment_locks (track_key, locked_by, why) values (tk, auth.uid(), nullif(left(btrim(coalesce(why, '')), 300), '')); else delete from public.comment_locks where track_key = tk; end if;
end $$;

-- ---------- members: pause (up to 24 hours; longer goes to the artist), lift a pause ----------
create table if not exists public.admin_requests (
  id bigserial primary key, admin_id uuid references auth.users on delete set null, target_user uuid not null references auth.users on delete cascade,
  hours int not null check (hours between 25 and 168), why text check (why is null or char_length(why) <= 300),
  status text not null default 'pending' check (status in ('pending', 'approved', 'declined')), created_at timestamptz not null default now(), decided_at timestamptz
);
alter table public.admin_requests enable row level security;
drop policy if exists "admins see their own requests, the artist sees all" on public.admin_requests;
create policy "admins see their own requests, the artist sees all" on public.admin_requests for select to authenticated using (admin_id = (select auth.uid()) or (select public.is_owner()));
revoke all on public.admin_requests from anon; grant select on public.admin_requests to authenticated;

create or replace function public.admin_pause_apply(uid uuid, hrs int, why text) returns timestamptz language plpgsql security definer set search_path = public as $$
declare old_until timestamptz; new_until timestamptz;
begin
  select timeout_until into old_until from public.user_status where user_id = uid;
  insert into public.user_status (user_id, timeouts, timeout_until) values (uid, 1, now() + make_interval(hours => hrs))
    on conflict (user_id) do update set timeouts = public.user_status.timeouts + 1, timeout_until = greatest(coalesce(public.user_status.timeout_until, now()), now() + make_interval(hours => hrs)), updated_at = now()
    returning timeout_until into new_until;
  insert into public.moderation_log (user_id, action, why) values (uid, 'admin_timeout', 'Paused for ' || hrs || ' h' || coalesce(': ' || nullif(btrim(left(why, 200)), ''), ''));
  insert into public.user_notifications (user_id, kind, title, body, link) values (uid, 'system', 'You’re paused for ' || hrs || ' hour' || case when hrs = 1 then '' else 's' end,
    'You can read and listen, but not comment or post until ' || to_char(new_until at time zone 'utc', 'Mon DD, HH24:MI') || ' UTC.' || coalesce(' Reason: ' || nullif(btrim(left(why, 200)), ''), ''), null);
  return old_until;
end $$;
revoke execute on function public.admin_pause_apply(uuid, int, text) from public, anon, authenticated;

create or replace function public.admin_timeout(uid uuid, hours int, why text) returns text language plpgsql security definer set search_path = public as $$
declare old_until timestamptz; rid bigint; nm text;
begin
  perform public.admin_target_ok(uid);
  if hours is null or hours not between 1 and 168 then raise exception 'bad_hours' using hint = 'From 1 hour to 7 days.'; end if;
  if hours <= 24 or public.is_owner() then
    select timeout_until into old_until from public.user_status where user_id = uid;
    perform public.admin_log('timeout', uid, hours || 'h', why, jsonb_build_object('timeout_until', old_until));
    perform public.admin_pause_apply(uid, hours, why);
    return 'applied';
  end if;
  perform public.admin_log('timeout_request', uid, hours || 'h', why, null);
  insert into public.admin_requests (admin_id, target_user, hours, why) values (auth.uid(), uid, hours, nullif(left(btrim(coalesce(why, '')), 300), '')) returning id into rid;
  nm := coalesce((select display_name from public.profiles where id = uid), 'a member');
  perform public.dev_notify('admin', 'An Admin asks to pause ' || nm || ' for ' || hours || ' hours', coalesce(nullif(btrim(left(why, 200)), ''), 'No reason given.') || ' Decide in the Admin menu → Requests.', 'ar:' || rid);
  return 'sent';
end $$;

create or replace function public.admin_untimeout(uid uuid, why text) returns void language plpgsql security definer set search_path = public as $$
declare old_until timestamptz;
begin
  perform public.admin_target_ok(uid);
  select timeout_until into old_until from public.user_status where user_id = uid;
  if old_until is null or old_until <= now() then return; end if;
  perform public.admin_log('timeout_clear', uid, null, why, jsonb_build_object('timeout_until', old_until));
  update public.user_status set timeout_until = null, updated_at = now() where user_id = uid;
  insert into public.moderation_log (user_id, action, why) values (uid, 'admin_untimeout', 'Pause lifted by an Admin');
end $$;

create or replace function public.admin_request_decide(rid bigint, ok boolean) returns void language plpgsql security definer set search_path = public as $$
declare r public.admin_requests;
begin
  if not public.is_owner() then raise exception 'not allowed'; end if;
  select * into r from public.admin_requests where id = rid for update; if not found then raise exception 'not_found'; end if;
  if r.status <> 'pending' then return; end if;
  update public.admin_requests set status = case when ok then 'approved' else 'declined' end, decided_at = now() where id = rid;
  if ok and not public.is_owner_id(r.target_user) then perform public.admin_pause_apply(r.target_user, r.hours, r.why); end if;
  if r.admin_id is not null then insert into public.user_notifications (user_id, kind, title, body, link) values (r.admin_id, 'system',
    case when ok then 'The artist approved your request' else 'The artist declined your request' end, 'Pause for ' || r.hours || ' hours.', '#/admin'); end if;
  update public.dev_notifications set read = true where ref = 'ar:' || rid;
end $$;

-- ---------- members' projects, stories, merch and community tracks ----------
create or replace function public.admin_item_hide(kind text, iid uuid, hide boolean, why text) returns void language plpgsql security definer set search_path = public as $$
declare who uuid; was boolean; reps int;
begin
  if kind = 'item' then select user_id, hidden, reports into who, was, reps from public.member_items where id = iid;
  elsif kind = 'track' then select user_id, hidden, reports into who, was, reps from public.community_tracks where id = iid;
  else raise exception 'bad_kind'; end if;
  if who is null then raise exception 'not_found'; end if;
  perform public.admin_target_ok(who);
  if was = hide then return; end if;
  perform public.admin_log(case when hide then 'item_hide' else 'item_restore' end, who, kind || ':' || iid, why, jsonb_build_object('kind', kind, 'hidden', was, 'reports', reps));
  if kind = 'item' then update public.member_items set hidden = hide, reports = case when hide then reports else 0 end where id = iid;
  else update public.community_tracks set hidden = hide, reports = case when hide then reports else 0 end where id = iid; end if;
end $$;

-- ---------- listening parties: mute, remove, end ----------
create or replace function public.admin_party_mute(pid uuid, uid uuid, minutes int, why text) returns void language plpgsql security definer set search_path = public as $$
declare p public.parties; old public.party_mutes; hid uuid[];
begin
  perform public.admin_target_ok(uid);
  select * into p from public.parties where id = pid; if not found then raise exception 'not_found'; end if;
  if p.status not in ('scheduled', 'live') then raise exception 'party_over'; end if;
  if uid = p.host then raise exception 'is_host' using hint = 'The host can’t be muted in their own party. End the party instead.'; end if;
  if minutes is null or minutes < 0 or minutes > 1440 then raise exception 'bad_minutes'; end if;
  select * into old from public.party_mutes where party_id = pid and user_id = uid;
  if minutes = 0 then   -- removed: muted for the rest of the party, and their messages in it are hidden
    select coalesce(array_agg(id), '{}') into hid from public.comments where track_key = 'party-' || pid::text and user_id = uid and not hidden;
    update public.comments set hidden = true, action = 'removed' where id = any(hid);
  end if;
  perform public.admin_log(case when minutes = 0 then 'party_remove' else 'party_mute' end, uid, pid::text, why,
    jsonb_build_object('until', old.until, 'removed', old.removed, 'had', old.party_id is not null, 'hid', to_jsonb(coalesce(hid, '{}'))));
  insert into public.party_mutes (party_id, user_id, until, removed, by_user) values (pid, uid, now() + make_interval(mins => case when minutes = 0 then 1440 else minutes end), minutes = 0, auth.uid())
    on conflict (party_id, user_id) do update set until = excluded.until, removed = excluded.removed, by_user = excluded.by_user, created_at = now();
end $$;

create or replace function public.admin_party_unmute(pid uuid, uid uuid) returns void language plpgsql security definer set search_path = public as $$
declare old public.party_mutes;
begin
  perform public.admin_target_ok(uid);
  select * into old from public.party_mutes where party_id = pid and user_id = uid; if not found then return; end if;
  perform public.admin_log('party_unmute', uid, pid::text, null, jsonb_build_object('until', old.until, 'removed', old.removed, 'had', true, 'hid', '[]'::jsonb));
  delete from public.party_mutes where party_id = pid and user_id = uid;
end $$;

create or replace function public.admin_party_end(pid uuid, why text) returns void language plpgsql security definer set search_path = public as $$
declare p public.parties;
begin
  select * into p from public.parties where id = pid; if not found then raise exception 'not_found'; end if;
  perform public.admin_target_ok(p.host);
  if p.status not in ('scheduled', 'live') then return; end if;
  perform public.admin_log('party_end', p.host, pid::text, why, jsonb_build_object('status', p.status, 'ended_at', p.ended_at));
  update public.parties set status = case when p.status = 'live' then 'ended' else 'cancelled' end, ended_at = now() where id = pid;
  insert into public.user_notifications (user_id, kind, title, body, link) values (p.host, 'system', 'An Admin ended your listening party', coalesce(nullif(btrim(left(why, 200)), ''), p.title), '#/party/' || pid);
end $$;

-- ---------- remixes: out of the contest (the artist still picks the winners) ----------
create or replace function public.admin_remix_flag(eid uuid, why text) returns void language plpgsql security definer set search_path = public as $$
declare e public.remix_entries;
begin
  select * into e from public.remix_entries where id = eid; if not found then raise exception 'not_found'; end if;
  perform public.admin_target_ok(e.user_id);
  if e.status not in ('pending', 'live') then return; end if;
  perform public.admin_log('remix_flag', e.user_id, eid::text, why, jsonb_build_object('status', e.status));
  update public.remix_entries set status = 'removed' where id = eid;
  perform public.dev_notify('admin', 'An Admin took a remix out of the contest', coalesce(nullif(btrim(left(why, 200)), ''), 'No reason given.') || ' You can undo it in the Admin menu → Actions.', 'rx:' || eid);
end $$;

-- ---------- lyric help: what's waiting, and decline / spam / recommend to the artist ----------
create or replace function public.admin_lyric_queue() returns table (track_key text, line int, norm text, heard text, votes int, newest timestamptz) language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  return query select h.track_key, h.line, h.norm, (array_agg(h.heard order by h.created_at))[1], count(*)::int, max(h.created_at) from public.lyric_help h
    where h.status = 'pending' group by h.track_key, h.line, h.norm order by max(h.created_at) desc limit 300;
end $$;
create or replace function public.admin_lyric_help(tk text, ln int, nrm text, verdict text) returns int language plpgsql security definer set search_path = public as $$
declare n int := 0; u record;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  if verdict not in ('decline', 'spam', 'recommend') then raise exception 'bad_verdict' using hint = 'Only the artist can use a suggestion; recommend it instead.'; end if;
  perform public.admin_log('lyric_' || verdict, null, left(tk, 160) || ':' || ln, left(nrm, 200), null);
  if verdict = 'recommend' then
    perform public.dev_notify('lyric', 'An Admin recommends a lyric fix', 'Line ' || (ln + 1) || ': “' || left(nrm, 160) || '”. Use it in Dev tools → Lyric help.', 'lh:' || left(tk, 160) || ':' || ln);
    return 0;
  elsif verdict = 'spam' then
    for u in select user_id from public.lyric_help where track_key = tk and line = ln and norm = nrm and status = 'pending' loop
      if public.is_owner_id(u.user_id) or public.is_admin_id(u.user_id) then continue; end if;
      insert into public.user_status (user_id, yellows) values (u.user_id, 1) on conflict (user_id) do update set yellows = public.user_status.yellows + 1, updated_at = now();
      insert into public.moderation_log (user_id, flag, action, why, body) values (u.user_id, 'yellow', 'lyric_spam', 'Lyric help marked as spam by an Admin', left(nrm, 600)); n := n + 1;
    end loop;
    update public.lyric_help set status = 'spam' where track_key = tk and line = ln and norm = nrm and status = 'pending';
  else
    update public.lyric_help set status = 'declined' where track_key = tk and line = ln and norm = nrm and status = 'pending'; get diagnostics n = row_count;
  end if;
  return n;
end $$;

-- ---------- feedback and payments (read only, nothing private) ----------
create or replace function public.admin_feedback() returns table (id bigint, kind text, body text, page text, build text, device text, status text, created_at timestamptz, name text) language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  return query select f.id, f.kind, f.body, f.page, f.build, f.device, f.status, f.created_at, coalesce(p.display_name, 'Member') from public.feedback f left join public.profiles p on p.id = f.user_id order by f.created_at desc limit 300;
end $$;
create or replace function public.admin_feedback_mark(fid bigint, st text) returns void language plpgsql security definer set search_path = public as $$
declare old text;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  if st not in ('new', 'seen', 'done') then raise exception 'bad_status'; end if;
  select status into old from public.feedback where id = fid; if old is null then raise exception 'not_found'; end if;
  if old = st then return; end if;
  perform public.admin_log('feedback', null, fid::text, st, jsonb_build_object('status', old));
  update public.feedback set status = st where id = fid;
end $$;
create or replace function public.admin_payments() returns table (id uuid, plan text, period text, status text, amount int, currency text, created_at timestamptz, due_at timestamptz, renewal boolean, name text) language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  return query select r.id, public.tier_name(r.tier), r.period, r.status, r.amount, r.currency, r.created_at, r.due_at, r.renewal, coalesce(p.display_name, 'Member')
    from public.badge_requests r left join public.profiles p on p.id = r.user_id where r.status in ('claimed', 'paid') order by r.created_at desc limit 200;
end $$;

-- ---------- the inbox: flagged comments and reported items ----------
create or replace function public.admin_flags() returns table (id uuid, track_key text, parent_id uuid, body text, flag text, why text, hidden boolean, action text, created_at timestamptz,
  user_id uuid, name text, pinned boolean, protected boolean) language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  return query select c.id, c.track_key, c.parent_id, c.body, c.flag, c.why, c.hidden, c.action, c.created_at, c.user_id, coalesce(p.display_name, c.display_name, 'Member'), c.pinned_at is not null,
    public.is_owner_id(c.user_id) or coalesce(p.admin_at is not null, false)
    from public.comments c left join public.profiles p on p.id = c.user_id
    where (c.flag <> 'green' or c.hidden) and c.created_at > now() - interval '14 days' order by c.created_at desc limit 200;
end $$;
-- every recent comment (visible or hidden), newest first, matching words or a conversation; with whether it's pinned and the conversation locked
create or replace function public.admin_comments(q text) returns table (id uuid, track_key text, parent_id uuid, body text, hidden boolean, action text, created_at timestamptz,
  user_id uuid, name text, pinned boolean, locked boolean, protected boolean) language plpgsql stable security definer set search_path = public as $$
declare w text := replace(replace(coalesce(btrim(q), ''), '%', ''), '_', '');
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  return query select c.id, c.track_key, c.parent_id, c.body, c.hidden, c.action, c.created_at, c.user_id, coalesce(p.display_name, c.display_name, 'Member'), c.pinned_at is not null,
    exists (select 1 from public.comment_locks l where l.track_key = c.track_key), public.is_owner_id(c.user_id) or coalesce(p.admin_at is not null, false)
    from public.comments c left join public.profiles p on p.id = c.user_id
    where w = '' or c.body ilike '%' || w || '%' or c.track_key = w or coalesce(p.display_name, '') ilike '%' || w || '%'
    order by c.created_at desc limit 150;
end $$;
create or replace function public.admin_reports() returns table (kind text, id uuid, title text, reports int, hidden boolean, user_id uuid, name text, created_at timestamptz, protected boolean)
  language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  return query
    select 'item'::text, i.id, i.title, i.reports, i.hidden, i.user_id, coalesce(p.display_name, 'Member'), i.created_at, public.is_owner_id(i.user_id) or coalesce(p.admin_at is not null, false)
      from public.member_items i left join public.profiles p on p.id = i.user_id where i.reports > 0 or i.hidden
    union all
    select 'track'::text, t.id, t.title, t.reports, t.hidden, t.user_id, coalesce(p.display_name, 'Member'), t.created_at, public.is_owner_id(t.user_id) or coalesce(p.admin_at is not null, false)
      from public.community_tracks t left join public.profiles p on p.id = t.user_id where t.reports > 0 or t.hidden
    order by 8 desc limit 200;
end $$;

-- ---------- members: find, look up, a private note to the artist, send anything to the artist ----------
create table if not exists public.admin_notes (
  id bigserial primary key, admin_id uuid references auth.users on delete set null, target_user uuid references auth.users on delete cascade,
  body text not null check (char_length(btrim(body)) between 1 and 1000), created_at timestamptz not null default now()
);
alter table public.admin_notes enable row level security;
drop policy if exists "admins see their own notes, the artist sees all" on public.admin_notes;
create policy "admins see their own notes, the artist sees all" on public.admin_notes for select to authenticated using (admin_id = (select auth.uid()) or (select public.is_owner()));
revoke all on public.admin_notes from anon; grant select on public.admin_notes to authenticated;

create or replace function public.admin_find(q text) returns table (id uuid, name text, handle text, iq real, admin boolean, owner boolean, paused_until timestamptz) language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  return query select p.id, p.display_name, p.handle, p.iq::real, p.admin_at is not null, public.is_owner_id(p.id), s.timeout_until
    from public.profiles p left join public.user_status s on s.user_id = p.id
    where coalesce(q, '') = '' or p.display_name ilike '%' || replace(replace(q, '%', ''), '_', '') || '%' or p.handle ilike '%' || replace(replace(q, '%', ''), '_', '') || '%'
    order by p.iq desc limit 50;
end $$;
create or replace function public.admin_member(uid uuid) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare p public.profiles; s public.user_status;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  select * into p from public.profiles where id = uid; if not found then raise exception 'not_found'; end if;
  select * into s from public.user_status where user_id = uid;
  return jsonb_build_object('id', p.id, 'name', p.display_name, 'handle', p.handle, 'iq', p.iq, 'badge', public.eff_badge(uid), 'admin', p.admin_at is not null, 'admin_at', p.admin_at,
    'owner', public.is_owner_id(uid), 'bio', p.bio,
    'status', jsonb_build_object('yellows', coalesce(s.yellows, 0), 'warnings', coalesce(s.warnings, 0), 'timeouts', coalesce(s.timeouts, 0), 'banned', coalesce(s.banned, false),
      'suspended', coalesce(s.suspended, false), 'paused_until', case when s.timeout_until > now() then s.timeout_until end),
    'history', coalesce((select jsonb_agg(jsonb_build_object('action', l.action, 'why', l.why, 'at', l.created_at) order by l.created_at desc) from (select * from public.moderation_log where user_id = uid order by created_at desc limit 30) l), '[]'),
    'comments', (select count(*) from public.comments where user_id = uid),
    'notes', coalesce((select jsonb_agg(jsonb_build_object('body', n.body, 'at', n.created_at, 'mine', n.admin_id = auth.uid()) order by n.created_at desc)
      from public.admin_notes n where n.target_user = uid and (n.admin_id = auth.uid() or public.is_owner())), '[]'));
end $$;
create or replace function public.admin_note(uid uuid, body text) returns void language plpgsql security definer set search_path = public as $$
declare nm text;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  if body is null or char_length(btrim(body)) not between 1 and 1000 then raise exception 'bad_note' using hint = 'Up to 1,000 characters.'; end if;
  perform public.admin_log('note', uid, null, left(btrim(body), 300), null);
  insert into public.admin_notes (admin_id, target_user, body) values (auth.uid(), uid, btrim(body));
  nm := coalesce((select display_name from public.profiles where id = uid), 'a member');
  if not public.is_owner() then perform public.dev_notify('admin', 'An Admin left a note about ' || nm, left(btrim(body), 300), 'an:' || uid); end if;
end $$;
create or replace function public.admin_escalate(k text, r text, body text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  if body is null or char_length(btrim(body)) not between 1 and 1000 then raise exception 'bad_note' using hint = 'Up to 1,000 characters.'; end if;
  perform public.admin_log('escalate', null, left(coalesce(k, 'other') || ':' || coalesce(r, ''), 200), left(btrim(body), 300), null);
  perform public.dev_notify('admin', 'An Admin sent you ' || case k when 'comment' then 'a comment' when 'member' then 'a member' when 'item' then 'a post' when 'party' then 'a party' else 'something' end,
    coalesce((select display_name from public.profiles where id = auth.uid()), 'An Admin') || ': ' || left(btrim(body), 300), left(coalesce(k, 'other') || ':' || coalesce(r, ''), 200));
end $$;

-- ---------- undo: the Admin within a day, the artist any time ----------
create or replace function public.admin_undo(aid bigint) returns void language plpgsql security definer set search_path = public as $$
declare a public.admin_actions; u jsonb; k text; id_ uuid;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  select * into a from public.admin_actions where id = aid for update; if not found then raise exception 'not_found'; end if;
  if not public.is_owner() and (a.admin_id is distinct from auth.uid() or a.created_at < now() - interval '1 day') then raise exception 'not allowed' using hint = 'Admins can undo their own actions for a day.'; end if;
  if a.undone_at is not null then return; end if;
  u := a.undo;
  if u is null then raise exception 'cant_undo' using hint = 'This one can’t be undone.'; end if;
  if a.action in ('comment_hide', 'comment_restore') then update public.comments set hidden = (u ->> 'hidden')::boolean, action = coalesce(u ->> 'action', 'none') where id = a.ref::uuid;
  elsif a.action in ('comment_pin', 'comment_unpin') then update public.comments set pinned_at = (u ->> 'pinned_at')::timestamptz, pinned_by = (u ->> 'pinned_by')::uuid where id = a.ref::uuid;
  elsif a.action in ('thread_lock', 'thread_unlock') then
    if (u ->> 'locked')::boolean then insert into public.comment_locks (track_key, locked_by) values (a.ref, a.admin_id) on conflict do nothing; else delete from public.comment_locks where track_key = a.ref; end if;
  elsif a.action in ('timeout', 'timeout_clear') then update public.user_status set timeout_until = (u ->> 'timeout_until')::timestamptz, updated_at = now() where user_id = a.target_user;
  elsif a.action in ('item_hide', 'item_restore') then k := u ->> 'kind'; id_ := split_part(a.ref, ':', 2)::uuid;
    if k = 'item' then update public.member_items set hidden = (u ->> 'hidden')::boolean, reports = (u ->> 'reports')::int where id = id_;
    else update public.community_tracks set hidden = (u ->> 'hidden')::boolean, reports = (u ->> 'reports')::int where id = id_; end if;
  elsif a.action in ('party_mute', 'party_remove', 'party_unmute') then
    if (u ->> 'had')::boolean then insert into public.party_mutes (party_id, user_id, until, removed, by_user) values (a.ref::uuid, a.target_user, (u ->> 'until')::timestamptz, coalesce((u ->> 'removed')::boolean, false), a.admin_id)
      on conflict (party_id, user_id) do update set until = excluded.until, removed = excluded.removed;
    else delete from public.party_mutes where party_id = a.ref::uuid and user_id = a.target_user; end if;
    update public.comments set hidden = false, action = 'restored' where id in (select (jsonb_array_elements_text(coalesce(u -> 'hid', '[]'::jsonb)))::uuid);
  elsif a.action = 'party_end' then update public.parties set status = u ->> 'status', ended_at = (u ->> 'ended_at')::timestamptz where id = a.ref::uuid;
  elsif a.action = 'remix_flag' then update public.remix_entries set status = u ->> 'status' where id = a.ref::uuid;
  elsif a.action = 'feedback' then update public.feedback set status = u ->> 'status' where id = a.ref::bigint;
  else raise exception 'cant_undo'; end if;
  update public.admin_actions set undone_at = now(), undone_by = auth.uid() where id = aid;
end $$;

-- ---------- benefits while someone holds the badge: VIP features and 2 GB more cloud space ----------
-- (the badge a person effectively holds: an Admin with no paid badge counts as VIP; a paid badge above it still wins)
create or replace function public.eff_badge(uid uuid) returns text language sql stable security definer set search_path = public as $$
  select case when exists (select 1 from public.owners o where o.user_id = uid) then 'vip' else coalesce((select case when p.badge = 'vip' and (p.badge_until is null or p.badge_until > now()) then 'vip'
    when p.creator then 'creator'
    when p.badge in ('critic', 'creator') and (p.badge_until is null or p.badge_until > now()) then p.badge
    when p.admin_at is not null then 'critic' else 'none' end from public.profiles p where p.id = uid), 'none') end
$$;
create or replace function public.cloud_base(uid uuid) returns bigint language sql stable security definer set search_path = public as $$
  select ((case public.eff_badge(uid) when 'vip' then 2000 when 'creator' then 500 when 'critic' then 200 else 100 end)
    + case when coalesce((select iq from public.profiles where id = uid), 1) >= public.master_at() then 250 else 0 end
    + case when exists (select 1 from public.profiles where id = uid and admin_at is not null) and not public.is_owner_id(uid) then 2000 else 0 end)::bigint * 1000000
$$;
revoke execute on function public.cloud_base(uuid) from public, anon, authenticated;

-- ---------- an index under every link (lookups and deletes stay fast) ----------
create index if not exists admin_actions_target_user_fk on public.admin_actions (target_user);
create index if not exists admin_notes_admin_id_fk on public.admin_notes (admin_id);
create index if not exists admin_notes_target_user_fk on public.admin_notes (target_user);
create index if not exists admin_requests_admin_id_fk on public.admin_requests (admin_id);
create index if not exists admin_requests_target_user_fk on public.admin_requests (target_user);
create index if not exists comment_locks_locked_by_fk on public.comment_locks (locked_by);
create index if not exists comments_pinned_by_fk on public.comments (pinned_by);
create index if not exists party_mutes_by_user_fk on public.party_mutes (by_user);
create index if not exists party_mutes_user_id_fk on public.party_mutes (user_id);

-- ---------- grants ----------
revoke all on function public.admin_set(uuid, boolean) from public, anon;
revoke execute on function public.admin_guard() from public, anon, authenticated;
grant execute on function public.is_admin_id(uuid), public.is_admin(), public.is_staff() to anon, authenticated;
do $$ declare f text; begin
  foreach f in array array['admin_set(uuid, boolean)', 'admin_comment_hide(uuid, boolean, text)', 'admin_comment_pin(uuid, boolean)', 'admin_thread_lock(text, boolean, text)',
    'admin_timeout(uuid, integer, text)', 'admin_untimeout(uuid, text)', 'admin_request_decide(bigint, boolean)', 'admin_item_hide(text, uuid, boolean, text)',
    'admin_party_mute(uuid, uuid, integer, text)', 'admin_party_unmute(uuid, uuid)', 'admin_party_end(uuid, text)', 'admin_remix_flag(uuid, text)', 'admin_lyric_queue()',
    'admin_lyric_help(text, integer, text, text)', 'admin_feedback()', 'admin_feedback_mark(bigint, text)', 'admin_payments()', 'admin_flags()', 'admin_comments(text)', 'admin_reports()',
    'admin_find(text)', 'admin_member(uuid)', 'admin_note(uuid, text)', 'admin_escalate(text, text, text)', 'admin_undo(bigint)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
end $$;

insert into public.sk_migrations (version, name) values ('0025', 'v3_27_admin') on conflict (version) do nothing;
