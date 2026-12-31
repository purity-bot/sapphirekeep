-- migration 0019 · 3.24.5 · one rule per action on the three tables where two rules overlapped
-- iq_rules, lyric_help_open and protected_lyrics each had a read rule that already lets the same people read every row (true), plus an
-- artist rule "for all", so every read was checked twice. The artist rule now covers only adding, changing and removing rows. Who can
-- read or write is exactly as before: the read rules are untouched, and the artist (is_owner) still does everything else.
drop policy if exists "rules owner" on public.iq_rules;
drop policy if exists "rules owner add" on public.iq_rules; create policy "rules owner add" on public.iq_rules for insert to authenticated with check ((select public.is_owner()));
drop policy if exists "rules owner change" on public.iq_rules; create policy "rules owner change" on public.iq_rules for update to authenticated using ((select public.is_owner())) with check ((select public.is_owner()));
drop policy if exists "rules owner remove" on public.iq_rules; create policy "rules owner remove" on public.iq_rules for delete to authenticated using ((select public.is_owner()));
drop policy if exists "owner opens lines" on public.lyric_help_open;
drop policy if exists "owner opens lines add" on public.lyric_help_open; create policy "owner opens lines add" on public.lyric_help_open for insert with check ((select public.is_owner()));
drop policy if exists "owner opens lines change" on public.lyric_help_open; create policy "owner opens lines change" on public.lyric_help_open for update using ((select public.is_owner())) with check ((select public.is_owner()));
drop policy if exists "owner opens lines remove" on public.lyric_help_open; create policy "owner opens lines remove" on public.lyric_help_open for delete using ((select public.is_owner()));
drop policy if exists "artist writes protected lyrics" on public.protected_lyrics;
drop policy if exists "artist adds protected lyrics" on public.protected_lyrics; create policy "artist adds protected lyrics" on public.protected_lyrics for insert to authenticated with check ((select public.is_owner()));
drop policy if exists "artist changes protected lyrics" on public.protected_lyrics; create policy "artist changes protected lyrics" on public.protected_lyrics for update to authenticated using ((select public.is_owner())) with check ((select public.is_owner()));
drop policy if exists "artist removes protected lyrics" on public.protected_lyrics; create policy "artist removes protected lyrics" on public.protected_lyrics for delete to authenticated using ((select public.is_owner()));
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
insert into public.sk_migrations (version, name) values ('0019', 'v3_24_5_policies') on conflict (version) do nothing;
