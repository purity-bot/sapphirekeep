-- migration 0018 · 3.24.5 · grants exactly as intended on Supabase, faster row rules, indexed links
-- Supabase gives every new table, function and sequence in public to anon and authenticated by default. The migrations before this
-- one revoked from public and anon but not from authenticated, so on a real project any signed-in member could call the server-only
-- functions (svc_*, stem_code, stems_settle, site_visitor_hash, relay_domain and the stem lock triggers) and every table
-- carried full write grants that only row security held back. Local tests never saw this: plain Postgres has no such defaults.
-- This migration (1) stops those defaults for anything made later, (2) takes the server-only functions back from members,
-- (3) sets every table's and sequence's grants to exactly what the migrations meant, (4) pins search_path on the last functions without
-- one, (5) indexes the 19 links (foreign keys) that had no index, (6) rewrites row rules to ask auth.uid() once per query, not per row,
-- (7) fixes the Renaissance upload rule, which refused every upload, and (8) adds the read rules that card and community removals need.
-- Row security is unchanged: who can see or change which rows is exactly as before. service_role (the server) keeps its grants.
alter default privileges in schema public revoke all on tables from anon, authenticated;
alter default privileges in schema public revoke all on functions from anon, authenticated;
alter default privileges in schema public revoke all on sequences from anon, authenticated;
-- (2) server-only functions: the backup-key service, the mail and relay workers, stem sales and settlement, and the lock triggers
revoke execute on function public.relay_domain() from public, anon, authenticated;
revoke execute on function public.site_visitor_hash() from public, anon, authenticated;
revoke execute on function public.stem_code(seller uuid, sale_no integer) from public, anon, authenticated;
revoke execute on function public.stem_licenses_lock() from public, anon, authenticated;
revoke execute on function public.stem_marks_lock() from public, anon, authenticated;
revoke execute on function public.stem_offers_guard() from public, anon, authenticated;
revoke execute on function public.stem_price_locks_lock() from public, anon, authenticated;
revoke execute on function public.stems_settle(tk text) from public, anon, authenticated;
revoke execute on function public.svc_account_rate(ih text) from public, anon, authenticated;
revoke execute on function public.svc_key_handle_free(h text) from public, anon, authenticated;
revoke execute on function public.svc_key_lookup(h text, ih text) from public, anon, authenticated;
revoke execute on function public.svc_key_result(uid uuid, ok boolean) from public, anon, authenticated;
revoke execute on function public.svc_key_save(uid uuid, h text, kh text, salt text) from public, anon, authenticated;
revoke execute on function public.svc_mail_done(mid bigint, err text) from public, anon, authenticated;
revoke execute on function public.svc_mail_next(lim integer) from public, anon, authenticated;
revoke execute on function public.svc_relay_deliver(a text, ct text, iv text, epk jsonb, size integer) from public, anon, authenticated;
revoke execute on function public.svc_relay_key(a text) from public, anon, authenticated;
revoke execute on function public.svc_stem_paid(rid uuid, sess text, amt integer, cur text, mail text) from public, anon, authenticated;
revoke execute on function public.svc_stems_pending() from public, anon, authenticated;
revoke execute on function public.svc_stems_stripe(tk text, ok boolean) from public, anon, authenticated;
revoke execute on function public.svc_verify_found(uid uuid, l jsonb) from public, anon, authenticated;
revoke execute on function public.svc_verify_get(uid uuid) from public, anon, authenticated;
-- (3) table grants, every table: the explicit grants the migrations made, plus two reads the app relies on (the owner's migration list, the release banner)
revoke all on public.alpha_codes from anon, authenticated;
grant select on public.alpha_codes to authenticated;
revoke all on public.alpha_keys from anon, authenticated;
grant select on public.alpha_keys to authenticated;
revoke all on public.badge_requests from anon, authenticated;
grant select on public.badge_requests to authenticated;
revoke all on public.comments from anon, authenticated;
grant select on public.comments to anon;
grant select, insert, update on public.comments to authenticated;
revoke all on public.community_reports from anon, authenticated;
revoke all on public.community_tracks from anon, authenticated;
grant select on public.community_tracks to anon;
grant select, insert, update, delete on public.community_tracks to authenticated;
revoke all on public.creator_applications from anon, authenticated;
grant select on public.creator_applications to authenticated;
revoke all on public.creator_data from anon, authenticated;
grant select, insert, update on public.creator_data to authenticated;
revoke all on public.creator_pages from anon, authenticated;
grant select on public.creator_pages to anon;
grant select, insert, update, delete on public.creator_pages to authenticated;
revoke all on public.creator_sends from anon, authenticated;
grant select on public.creator_sends to authenticated;
revoke all on public.dev_notifications from anon, authenticated;
grant select, update on public.dev_notifications to authenticated;
revoke all on public.follows from anon, authenticated;
grant select on public.follows to anon;
grant select, insert, delete on public.follows to authenticated;
revoke all on public.iq_events from anon, authenticated;
grant select on public.iq_events to authenticated;
revoke all on public.iq_rules from anon, authenticated;
grant select on public.iq_rules to anon;
grant select, insert, update, delete on public.iq_rules to authenticated;
revoke all on public.listens from anon, authenticated;
revoke all on public.lyric_checks from anon, authenticated;
grant select on public.lyric_checks to authenticated;
revoke all on public.lyric_edits from anon, authenticated;
grant select on public.lyric_edits to anon;
grant select on public.lyric_edits to authenticated;
revoke all on public.lyric_help from anon, authenticated;
grant select on public.lyric_help to authenticated;
revoke all on public.lyric_help_open from anon, authenticated;
grant select on public.lyric_help_open to anon;
grant select, insert, update, delete on public.lyric_help_open to authenticated;
revoke all on public.lyric_notes from anon, authenticated;
grant select on public.lyric_notes to anon;
grant select, insert, update, delete on public.lyric_notes to authenticated;
revoke all on public.mail_out from anon, authenticated;
revoke all on public.moderation_log from anon, authenticated;
grant select on public.moderation_log to authenticated;
revoke all on public.moderation_terms from anon, authenticated;
grant select, insert, update, delete on public.moderation_terms to authenticated;
revoke all on public.orders from anon, authenticated;
grant select, update on public.orders to authenticated;
revoke all on public.owners from anon, authenticated;
grant select on public.owners to authenticated;
revoke all on public.parties from anon, authenticated;
grant select on public.parties to anon;
grant select on public.parties to authenticated;
revoke all on public.profiles from anon, authenticated;
grant select on public.profiles to anon;
grant select, insert, update on public.profiles to authenticated;
revoke all on public.protected_lyrics from anon, authenticated;
grant select, insert, update, delete on public.protected_lyrics to authenticated;
revoke all on public.rating_stats from anon, authenticated;
grant select on public.rating_stats to anon;
grant select on public.rating_stats to authenticated;
revoke all on public.ratings from anon, authenticated;
grant select on public.ratings to anon;
grant select, insert, update, delete on public.ratings to authenticated;
revoke all on public.relay_aliases from anon, authenticated;
revoke all on public.relay_config from anon, authenticated;
revoke all on public.relay_messages from anon, authenticated;
revoke all on public.release_reminders from anon, authenticated;
grant select on public.release_reminders to authenticated;
revoke all on public.release_schedule from anon, authenticated;
revoke all on public.release_state from anon, authenticated;
grant select on public.release_state to anon;
grant select on public.release_state to authenticated;
revoke all on public.remix_contests from anon, authenticated;
grant select on public.remix_contests to anon;
grant select on public.remix_contests to authenticated;
revoke all on public.remix_entries from anon, authenticated;
grant select on public.remix_entries to anon;
grant select on public.remix_entries to authenticated;
revoke all on public.remix_marks from anon, authenticated;
grant select on public.remix_marks to authenticated;
revoke all on public.remix_votes from anon, authenticated;
grant select on public.remix_votes to authenticated;
revoke all on public.ren_items from anon, authenticated;
grant select, insert, delete on public.ren_items to authenticated;
revoke all on public.ren_projects from anon, authenticated;
grant select, delete on public.ren_projects to authenticated;
revoke all on public.reviews from anon, authenticated;
grant select on public.reviews to anon;
grant select, insert, update, delete on public.reviews to authenticated;
revoke all on public.sapphire_key_tries from anon, authenticated;
revoke all on public.sapphire_keys from anon, authenticated;
revoke all on public.sapphire_learn from anon, authenticated;
grant select, delete on public.sapphire_learn to authenticated;
revoke all on public.seller_checks from anon, authenticated;
grant select on public.seller_checks to authenticated;
revoke all on public.site_presence from anon, authenticated;
revoke all on public.site_salts from anon, authenticated;
revoke all on public.site_stats_anchor from anon, authenticated;
revoke all on public.site_visit_counts from anon, authenticated;
revoke all on public.site_visits from anon, authenticated;
revoke all on public.sk_migrations from anon, authenticated;
grant select on public.sk_migrations to authenticated;
revoke all on public.skip_map_uses from anon, authenticated;
grant select on public.skip_map_uses to authenticated;
revoke all on public.sound_dl_marks from anon, authenticated;
grant select on public.sound_dl_marks to authenticated;
revoke all on public.sound_downloads from anon, authenticated;
grant select on public.sound_downloads to authenticated;
revoke all on public.stem_codes from anon, authenticated;
revoke all on public.stem_flags from anon, authenticated;
grant select on public.stem_flags to authenticated;
revoke all on public.stem_keys from anon, authenticated;
revoke all on public.stem_licenses from anon, authenticated;
grant select on public.stem_licenses to authenticated;
revoke all on public.stem_marks from anon, authenticated;
revoke all on public.stem_offers from anon, authenticated;
revoke all on public.stem_payment_holds from anon, authenticated;
revoke all on public.stem_price_locks from anon, authenticated;
revoke all on public.stem_prints from anon, authenticated;
revoke all on public.stem_requests from anon, authenticated;
grant select on public.stem_requests to authenticated;
revoke all on public.user_active_days from anon, authenticated;
revoke all on public.user_notifications from anon, authenticated;
grant select, update, delete on public.user_notifications to authenticated;
revoke all on public.user_status from anon, authenticated;
grant select on public.user_status to authenticated;
-- sequences: members only draw numbers for the three tables they insert into
revoke all on sequence public.alpha_no_seq from anon, authenticated;
revoke all on sequence public.creator_sends_id_seq from anon, authenticated;
grant usage on sequence public.creator_sends_id_seq to authenticated;
revoke all on sequence public.dev_notifications_id_seq from anon, authenticated;
revoke all on sequence public.iq_events_id_seq from anon, authenticated;
grant usage on sequence public.iq_events_id_seq to authenticated;
revoke all on sequence public.listens_id_seq from anon, authenticated;
revoke all on sequence public.lyric_help_id_seq from anon, authenticated;
revoke all on sequence public.mail_out_id_seq from anon, authenticated;
revoke all on sequence public.moderation_log_id_seq from anon, authenticated;
revoke all on sequence public.orders_id_seq from anon, authenticated;
revoke all on sequence public.relay_messages_id_seq from anon, authenticated;
revoke all on sequence public.ren_items_id_seq from anon, authenticated;
revoke all on sequence public.sapphire_key_tries_id_seq from anon, authenticated;
revoke all on sequence public.skip_map_uses_id_seq from anon, authenticated;
revoke all on sequence public.stem_flags_id_seq from anon, authenticated;
revoke all on sequence public.stem_licenses_id_seq from anon, authenticated;
revoke all on sequence public.stem_payment_holds_id_seq from anon, authenticated;
revoke all on sequence public.stem_price_locks_id_seq from anon, authenticated;
revoke all on sequence public.stem_wm_seq from anon, authenticated;
revoke all on sequence public.user_notifications_id_seq from anon, authenticated;
grant usage on sequence public.user_notifications_id_seq to authenticated;
-- (4) every function in public names its search_path
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace
      and not coalesce(exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%'), false)
      and p.proname <> 'rls_auto_enable' and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e') loop
    execute format('alter function %s set search_path = public', f.sig);
  end loop;
end $$;
-- (5) an index for each link that had none (deletes and joins on these columns no longer scan the whole table)
create index if not exists alpha_codes_used_by_fk on public.alpha_codes (used_by);
create index if not exists comments_user_id_fk on public.comments (user_id);
create index if not exists community_reports_user_id_fk on public.community_reports (user_id);
create index if not exists creator_applications_user_id_fk on public.creator_applications (user_id);
create index if not exists creator_sends_user_id_fk on public.creator_sends (user_id);
create index if not exists lyric_checks_user_id_fk on public.lyric_checks (user_id);
create index if not exists lyric_edits_user_id_fk on public.lyric_edits (user_id);
create index if not exists lyric_help_user_id_fk on public.lyric_help (user_id);
create index if not exists lyric_notes_user_id_fk on public.lyric_notes (user_id);
create index if not exists relay_aliases_user_id_fk on public.relay_aliases (user_id);
create index if not exists relay_messages_alias_fk on public.relay_messages (alias);
create index if not exists remix_entries_user_id_fk on public.remix_entries (user_id);
create index if not exists remix_votes_entry_id_fk on public.remix_votes (entry_id);
create index if not exists remix_votes_user_id_fk on public.remix_votes (user_id);
create index if not exists stem_keys_track_key_fk on public.stem_keys (track_key);
create index if not exists stem_offers_owner_fk on public.stem_offers (owner);
create index if not exists stem_requests_buyer_fk on public.stem_requests (buyer);
create index if not exists stem_requests_track_key_fk on public.stem_requests (track_key);
create index if not exists user_notifications_from_user_fk on public.user_notifications (from_user);
-- (6) row rules ask auth.uid() / auth.role() / auth.jwt() once per query: (select auth.uid()) instead of auth.uid()
do $$ declare p record; q text; w text; begin
  for p in select pol.polname, cls.relname, pg_get_expr(pol.polqual, pol.polrelid) as qual, pg_get_expr(pol.polwithcheck, pol.polrelid) as wc
      from pg_policy pol join pg_class cls on cls.oid = pol.polrelid where cls.relnamespace = 'public'::regnamespace loop
    q := regexp_replace(p.qual, '(?<!SELECT )auth\.(uid|role|jwt)\(\)', '(SELECT auth.\1())', 'g');
    w := regexp_replace(p.wc, '(?<!SELECT )auth\.(uid|role|jwt)\(\)', '(SELECT auth.\1())', 'g');
    if q is distinct from p.qual then execute format('alter policy %I on public.%I using (%s)', p.polname, p.relname, q); end if;
    if w is distinct from p.wc then execute format('alter policy %I on public.%I with check (%s)', p.polname, p.relname, w); end if;
  end loop;
end $$;
-- (7) Renaissance cloud uploads: since 3.23 the upload rule compared the file against ren_items' own display name (inside the
-- sub-query "name" meant i.name, not the file's path), so no upload could ever pass. It now names the file: objects.name.
do $$ begin
  if to_regclass('storage.objects') is not null then
    drop policy if exists "ren upload own listed file" on storage.objects;
    create policy "ren upload own listed file" on storage.objects for insert to authenticated with check (bucket_id = 'renaissance'
      and split_part(objects.name, '/', 1) = (select auth.uid())::text
      and exists (select 1 from public.ren_items i where i.path = objects.name and i.user_id = (select auth.uid())));
    -- (8) Storage's remove() and upsert need a read rule as well as the write rule. Calling cards (saved with upsert) and community
    -- uploads (removed when a share is taken down) had none, so replacing a card and removing a community file quietly failed.
    -- Both buckets are public for listening, so these only let the API see your own files (and the artist see community files).
    drop policy if exists "cards read own" on storage.objects;
    create policy "cards read own" on storage.objects for select to authenticated using (bucket_id = 'cards' and name = (select auth.uid())::text || '.png');
    drop policy if exists "community read own folder" on storage.objects;
    create policy "community read own folder" on storage.objects for select to authenticated using (bucket_id = 'community'
      and (split_part(name, '/', 1) = (select auth.uid())::text or public.is_owner()));
  end if;
end $$;
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
insert into public.sk_migrations (version, name) values ('0018', 'v3_24_5_grants') on conflict (version) do nothing;
