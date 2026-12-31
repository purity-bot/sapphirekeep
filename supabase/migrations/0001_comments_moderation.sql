-- ============================================================================
-- migration 0001 · 3.10 · song comments, star ratings, the comment analyzer and moderation
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- ============================================================================
-- sapphirekeep: song comments, star ratings and moderation for Supabase
-- The first migration (3.24: the setup is now one small file per update; supabase-setup.sql is all of them in order).
-- ============================================================================

-- gen_random_uuid() is built into Postgres 13+, which Supabase uses

-- ---------- tables ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users on delete cascade,
  display_name text not null check (char_length(display_name) between 1 and 40),
  created_at timestamptz not null default now()
);
alter table public.profiles add column if not exists iq numeric(12,1) not null default 1;
alter table public.profiles add column if not exists badge text not null default 'none';
alter table public.profiles add column if not exists badge_until timestamptz;
alter table public.profiles add column if not exists vinyl text;
alter table public.profiles add column if not exists theme_url text;
alter table public.profiles add column if not exists creator boolean not null default false; -- approved Creator (given by the owner, no end date)
alter table public.profiles add column if not exists storage_plus_until timestamptz; -- Storage+ (+635 GB, Studio + sound), paid monthly
create table if not exists public.owners (user_id uuid primary key references auth.users on delete cascade);
create table if not exists public.comments (
  id uuid primary key default gen_random_uuid(),
  track_key text not null check (char_length(track_key) between 1 and 200),
  parent_id uuid references public.comments on delete cascade,
  reply_to text check (char_length(reply_to) <= 40),
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  display_name text not null default '',
  body text not null check (char_length(body) between 1 and 5200),
  flag text not null default 'green',
  action text not null default 'none',
  why text, words text[], score real, directed boolean not null default false,
  hidden boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.comments add column if not exists by_owner boolean not null default false;
-- the moment in the song (in seconds) when the comment was written
alter table public.comments add column if not exists pos real check (pos is null or (pos >= 0 and pos < 86400));
create index if not exists comments_track on public.comments (track_key, created_at);
create index if not exists comments_parent on public.comments (parent_id);
create table if not exists public.ratings (
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  track_key text not null check (char_length(track_key) between 1 and 200),
  stars int not null check (stars between 0 and 5),
  updated_at timestamptz not null default now(),
  primary key (user_id, track_key)
);
create table if not exists public.moderation_terms (category text primary key, terms text not null default '');
create table if not exists public.user_status (
  user_id uuid primary key references auth.users on delete cascade,
  yellows int not null default 0, warnings int not null default 0, timeouts int not null default 0,
  banned boolean not null default false, suspended boolean not null default false, aggressive boolean not null default false,
  timeout_until timestamptz, watch_until timestamptz, updated_at timestamptz not null default now()
);
create table if not exists public.moderation_log (
  id bigserial primary key, user_id uuid, comment_id uuid, flag text, action text, why text, words text[], body text, created_at timestamptz not null default now()
);

-- ---------- helpers ----------
create or replace function public.is_owner() returns boolean language sql stable security definer set search_path = public as
$$ select exists (select 1 from public.owners where user_id = auth.uid()) $$;

create or replace function public.can_post() returns boolean language sql stable security definer set search_path = public as
$$ select not exists (select 1 from public.user_status s where s.user_id = auth.uid()
     and (s.banned or s.suspended or (s.timeout_until is not null and s.timeout_until > now()))) $$;

create or replace function public.my_status() returns public.user_status language sql stable security definer set search_path = public as
$$ select * from public.user_status where user_id = auth.uid() $$;

-- ---------- the analyzer (same rules as the app's mod.js) ----------
create or replace function public.mod_tokens(t text) returns text[] language plpgsql immutable as $$
declare raw text[]; w text; out text[] := '{}';
begin
  t := lower(coalesce(t, ''));
  t := regexp_replace(t, '[’'']', '', 'g');
  t := regexp_replace(t, '(\w)[.\-_](?=\w)', '\1', 'g');
  t := regexp_replace(t, '(?<=\w)\*+|\*+(?=\w)', '#', 'g');
  raw := regexp_split_to_array(t, '[^a-z0-9@$!#]+');
  foreach w in array raw loop
    if w = '' or w = '!' or w = '$' then continue; end if;
    if w ~ '[a-z]' then
      if left(w, 1) = '@' then w := '@' || translate(substr(w, 2), '013457@$!', 'oieasta' || 'si');
      else w := translate(w, '013457@$!', 'oieasta' || 'si'); end if;
    end if;
    out := out || w;
  end loop;
  return out;
end $$;

create or replace function public.mod_list(cat text) returns text[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(distinct x) filter (where x <> ''), '{}')
  from (select array_to_string(public.mod_tokens(trim(e)), ' ') as x
        from public.moderation_terms m, unnest(regexp_split_to_array(m.terms, '[,\n]')) e where m.category = cat) s
$$;

-- every position in tok where a listed word or phrase appears (plurals, stretched letters, censoring, compounds)
create or replace function public.mod_find(tok text[], list text[]) returns table (i int, w text) language plpgsql immutable as $$
declare n int := coalesce(array_length(tok, 1), 0); k int; j int; word text; s text; a text; b text; hit text; line text; p text; pos int;
begin
  for k in 1..n loop
    word := tok[k]; hit := null;
    foreach s in array array[word,
        case when word ~ 'ing$' and length(word) >= 7 then left(word, -3) end, case when word ~ 'ers$' and length(word) >= 7 then left(word, -3) end,
        case when word ~ 'er$' and length(word) >= 6 then left(word, -2) end, case when word ~ 'ed$' and length(word) >= 6 then left(word, -2) end,
        case when word ~ 'es$' and length(word) >= 6 then left(word, -2) end, case when word ~ 's$' and length(word) >= 5 then left(word, -1) end,
        case when word ~ 'y$' and length(word) >= 5 then left(word, -1) end, case when word ~ 'ly$' and length(word) >= 6 then left(word, -2) end] loop
      if s is not null and s = any(list) then hit := s; exit; end if;
    end loop;
    if hit is null and word <> regexp_replace(word, '(.)\1+', '\1', 'g') then
      select x into hit from unnest(list) x where position(' ' in x) = 0 and regexp_replace(x, '(.)\1+', '\1', 'g') = regexp_replace(word, '(.)\1+', '\1', 'g') limit 1;
    end if;
    if hit is null and position('#' in word) > 0 then
      select x into hit from unnest(list) x where x ~ ('^' || replace(word, '#', '[a-z]{1,3}') || '$') limit 1;
    end if;
    if hit is not null then i := k - 1; w := hit; return next; continue; end if;
    if length(word) >= 6 then
      for j in 3..length(word) - 3 loop
        a := left(word, j); b := substr(word, j + 1);
        if a = any(list) and (b = any(list) or (length(b) <= 5 and b ~ '^(head|face|hole|bag|wad|wipe|ass|er|y)$')) then
          i := k - 1; w := a; return next;
          if b = any(list) then w := b; return next; end if;
          exit;
        end if;
      end loop;
    end if;
  end loop;
  line := ' ' || array_to_string(tok, ' ') || ' ';
  foreach p in array list loop
    if position(' ' in p) > 0 then
      pos := position(' ' || p || ' ' in line);
      if pos > 0 then i := coalesce(array_length(regexp_split_to_array(trim(left(line, pos)), ' '), 1), 0); if trim(left(line, pos)) = '' then i := 0; end if; w := p; return next; end if;
    end if;
  end loop;
end $$;

create or replace function public.mod_analyze(body text, is_reply boolean, parent_flag text, pile int,
  out flag text, out why text, out score real, out directed boolean, out words text[]) language plpgsql stable security definer set search_path = public as $$
declare tok text[] := public.mod_tokens(body); you int[]; prof int[]; ins int[]; har int; hat int; sel int; asl int; ctx int := 0; mock int := 0; csam boolean;
        badpos int[]; k int; distinct_ins int; ctxw text[]; badw text[];
begin
  select coalesce(array_agg(o - 1), '{}') into you from unnest(tok) with ordinality u(x, o)
    where x in ('you','youre','your','yours','ur','u','ya','yourself','yall','thou') or left(x, 1) = '@';
  select coalesce(array_agg(f.i), '{}'), coalesce(array_agg(f.w), '{}') into prof, badw from public.mod_find(tok, public.mod_list('profanity')) f;
  select coalesce(array_agg(f.i), '{}') into ins from public.mod_find(tok, public.mod_list('insult')) f;
  select count(distinct f.w) into distinct_ins from public.mod_find(tok, public.mod_list('insult')) f;
  badw := badw || coalesce((select array_agg(f.w) from public.mod_find(tok, public.mod_list('insult')) f), '{}');
  select count(*) into har from public.mod_find(tok, public.mod_list('harassment'));
  select count(*) into hat from public.mod_find(tok, public.mod_list('hate'));
  badw := badw || coalesce((select array_agg(f.w) from public.mod_find(tok, public.mod_list('harassment')) f), '{}') || coalesce((select array_agg(f.w) from public.mod_find(tok, public.mod_list('hate')) f), '{}');
  select count(*) into sel from public.mod_find(tok, public.mod_list('selfharm'));
  select count(*) into asl from public.mod_find(tok, public.mod_list('assault'));
  badpos := prof || ins || coalesce((select array_agg(f.i) from public.mod_find(tok, public.mod_list('harassment')) f), '{}') || coalesce((select array_agg(f.i) from public.mod_find(tok, public.mod_list('hate')) f), '{}');
  directed := exists (select 1 from unnest(ins || prof) b, unnest(you) y where abs(b - y) <= 4) or (is_reply and cardinality(ins) > 0);
  score := cardinality(prof) * 1 + cardinality(ins) * 2 + har * 5 + hat * 6;
  if directed then score := score + (cardinality(ins) * 2 + cardinality(prof)) * 0.5; end if;
  select count(*), coalesce(array_agg(f.w), '{}') into ctx, ctxw from public.mod_find(tok, public.mod_list('context')) f
    where exists (select 1 from unnest(badpos) b where abs(b - f.i) <= 3 and b <> f.i);
  score := score + ctx;
  select count(*) into mock from unnest(tok) with ordinality u(x, o)
    where x in ('lmao','lmfao','lol','fr','frfr','haha','ha') and exists (select 1 from unnest(badpos) b where abs(b - (o - 1)) <= 4 and b <> o - 1);
  score := score + mock * 0.5;
  csam := exists (select 1 from public.mod_find(tok, public.mod_list('minor')) m, public.mod_find(tok, public.mod_list('sexual')) s where abs(m.i - s.i) <= 4);
  words := (select array_agg(distinct x) from unnest(badw || ctxw) x);
  flag := 'green'; why := null;
  if csam then flag := 'csam'; why := 'Sexual content involving minors';
  elsif hat > 0 then flag := 'red'; why := 'Hate speech';
  elsif har > 0 then flag := 'red'; why := 'Harassment or a threat';
  elsif sel > 0 then flag := 'care'; why := 'Self-harm';
  elsif asl > 0 then flag := 'care'; why := 'Sexual assault';
  elsif score >= 6 or distinct_ins >= 3 then flag := 'red'; why := case when directed then 'Insults aimed at someone' else 'Several insults' end;
  elsif score >= 2.5 and (directed or cardinality(ins) > 0) then
    flag := 'yellow'; why := 'Possibly hostile';
    if is_reply and parent_flag = 'green' and pile >= 2 then flag := 'red'; why := 'Joining a pile-on'; end if;
  end if;
end $$;

-- ---------- every new comment is checked here, and the escalation ladder applied ----------
-- refuses anyone who is banned, paused or under review
create or replace function public.mod_gate(uid uuid) returns void language plpgsql security definer set search_path = public as $$
declare st public.user_status;
begin
  insert into public.user_status (user_id) values (uid) on conflict (user_id) do nothing;
  select * into st from public.user_status where user_id = uid;
  if st.banned then raise exception 'banned' using hint = 'This account can no longer comment.'; end if;
  if st.suspended then raise exception 'suspended' using hint = 'This account is paused while a comment is reviewed.'; end if;
  if st.timeout_until is not null and st.timeout_until > now() then raise exception 'timeout:%', to_char(st.timeout_until at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'); end if;
end $$;

-- the escalation ladder, shared by comments, reviews and lyric thoughts
create or replace function public.mod_ladder(uid uuid, f text, w text, wl text[], body text, ref uuid, out act text, out hide boolean)
language plpgsql security definer set search_path = public as $$
declare st public.user_status; nowt timestamptz := now();
begin
  act := 'none'; hide := false;
  select * into st from public.user_status where user_id = uid for update;
  if f = 'care' then act := 'care'; hide := true;
  elsif f = 'csam' then act := 'suspended'; hide := true; st.suspended := true;
  elsif f = 'yellow' then
    if st.aggressive then act := 'deleted'; hide := true;
    elsif (st.watch_until is not null and st.watch_until > nowt) or st.warnings > 0 then
      st.warnings := st.warnings + 1; st.watch_until := nowt + interval '72 hours'; act := 'warning';
    else
      st.yellows := st.yellows + 1;
      if st.yellows >= 2 then st.yellows := 0; st.warnings := st.warnings + 1; st.watch_until := nowt + interval '72 hours'; act := 'warning'; else act := 'silent'; end if;
    end if;
  elsif f = 'red' then
    hide := true;
    if st.aggressive then
      if st.timeouts >= 2 then st.banned := true; act := 'ban';
      else st.timeouts := st.timeouts + 1; st.timeout_until := nowt + interval '7 days'; act := 'final_timeout'; end if;
    elsif st.watch_until is not null and st.watch_until > nowt then
      st.timeouts := st.timeouts + 1; st.timeout_until := nowt + case when st.timeouts = 1 then interval '24 hours' else interval '7 days' end; st.aggressive := true; act := 'timeout';
    else st.warnings := st.warnings + 1; st.watch_until := nowt + interval '72 hours'; act := 'warning'; end if;
  end if;
  if act = 'warning' and st.warnings >= 3 then
    st.timeouts := st.timeouts + 1; st.timeout_until := nowt + case when st.timeouts = 1 then interval '24 hours' else interval '7 days' end; st.aggressive := true; act := 'timeout';
  end if;
  update public.user_status set yellows = st.yellows, warnings = st.warnings, timeouts = st.timeouts, banned = st.banned, suspended = st.suspended,
    aggressive = st.aggressive, timeout_until = st.timeout_until, watch_until = st.watch_until, updated_at = nowt where user_id = uid;
  if act <> 'none' then insert into public.moderation_log (user_id, comment_id, flag, action, why, words, body) values (uid, ref, f, act, w, wl, left(body, 600)); end if;
  if act = 'warning' then perform public.iq_award(uid, 'warning', public.iq_pts('warning', 0), 'w:' || ref);
  elsif act in ('timeout', 'final_timeout', 'ban') then perform public.iq_award(uid, 'pause', public.iq_pts('pause', 0), 'p:' || ref); end if;
end $$;

create or replace function public.comments_check() returns trigger language plpgsql security definer set search_path = public as $$
declare r record; l record; pflag text; pile int := 0;
begin
  if new.user_id is distinct from auth.uid() then raise exception 'not allowed'; end if;
  perform public.mod_gate(new.user_id);
  new.created_at := now(); new.id := gen_random_uuid();
  new.by_owner := exists (select 1 from public.owners where user_id = new.user_id);
  new.display_name := coalesce((select display_name from public.profiles where id = new.user_id), 'Listener');
  if new.parent_id is not null then
    select flag into pflag from public.comments where id = new.parent_id;
    select count(*) into pile from public.comments c where c.parent_id = new.parent_id and c.user_id <> new.user_id and c.flag in ('yellow', 'red') and c.directed;
  end if;
  select * into r from public.mod_analyze(new.body, new.parent_id is not null, pflag, pile);
  new.flag := r.flag; new.why := r.why; new.score := r.score; new.directed := r.directed; new.words := r.words;
  select * into l from public.mod_ladder(new.user_id, r.flag, r.why, r.words, new.body, new.id);
  new.action := l.act; new.hidden := l.hide;
  return new;
end $$;
drop trigger if exists comments_check on public.comments;
create trigger comments_check before insert on public.comments for each row execute function public.comments_check();

-- display names go through the same check
create or replace function public.profiles_check() returns trigger language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if tg_op = 'UPDATE' and new.display_name = old.display_name then return new; end if;
  new.display_name := trim(new.display_name);
  select * into r from public.mod_analyze(new.display_name, false, null, 0);
  if r.flag <> 'green' or (select count(*) from public.mod_find(public.mod_tokens(new.display_name), public.mod_list('profanity') || public.mod_list('insult'))) > 0
    then raise exception 'name_not_allowed' using hint = 'Please pick a different display name.'; end if;
  return new;
end $$;
-- IQ and badges only change through the server's own functions or the owner; vinyl and theme song are Master rewards.
-- This runs with the caller's role (not as the database owner), so it can tell a visitor's edit from the server's own.
create or replace function public.profiles_guard() returns trigger language plpgsql set search_path = public as $$
begin
  if current_user in ('authenticated', 'anon') and not public.is_owner() then
    if tg_op = 'INSERT' then new.iq := 1; new.badge := 'none'; new.badge_until := null; new.vinyl := null; new.theme_url := null; new.creator := false; new.storage_plus_until := null;
    else
      new.iq := old.iq; new.badge := old.badge; new.badge_until := old.badge_until; new.creator := old.creator; new.storage_plus_until := old.storage_plus_until;
      new := jsonb_populate_record(new, jsonb_build_object('resale_flags', to_jsonb(old) -> 'resale_flags'));   -- resale flags are the server's to set
      if old.iq < public.master_at() then new.vinyl := old.vinyl; end if;
      -- 3.22: theme music is for Masters, VIP Creators and the site owner
      if old.iq < public.master_at() and not (old.badge = 'vip' and coalesce(old.badge_until > now(), true)) then new.theme_url := old.theme_url; end if;
    end if;
  end if;
  if new.badge not in ('none', 'critic', 'creator', 'vip') then raise exception 'bad_badge'; end if;
  if new.vinyl is not null and new.vinyl not in ('liquid-black', 'liquid-white', 'smoke', 'royal-ore', 'platinum', 'diamond', 'onyx', 'bw-metal', 'inverted-heaven', 'aurora', 'molten-gold', 'midnight-sapphire', 'rose-quartz', 'obsidian-flame') then raise exception 'bad_vinyl'; end if;
  -- 3.22: WAV or MP3; the part after # holds the theme settings (12-second section, fades, transition sounds)
  if new.theme_url is not null and (new.theme_url !~* '^https://[^\s"<>#]+\.(wav|mp3)(\?[^\s"<>#]*)?(#[a-z0-9=&.%_-]*)?$' or char_length(new.theme_url) > 1200) then raise exception 'theme_must_be_wav' using hint = 'Use a WAV or MP3 file.'; end if;
  return new;
end $$;
drop trigger if exists profiles_guard on public.profiles;
create trigger profiles_guard before insert or update on public.profiles for each row execute function public.profiles_guard();

drop trigger if exists profiles_check on public.profiles;
create trigger profiles_check before insert or update on public.profiles for each row execute function public.profiles_check();

-- the record of updates: only the site owner reads it (Dev tools → Database updates)
drop policy if exists "owner reads migrations" on public.sk_migrations;
create policy "owner reads migrations" on public.sk_migrations for select using (public.is_owner());

insert into public.sk_migrations (version, name) values ('0001', 'comments_moderation') on conflict (version) do nothing;
