#!/usr/bin/env bash
# sapphirekeep · move the release forward, only when you run the workflow by hand and ask for it (3.24.5)
# ALPHA_ROUND=true   → the Alpha round goes up by one: Alpha builds of the old round ask testers to open the new one at /alpha/
# CHANNEL=alpha|beta|public → the channel every build checks (keep = unchanged)
# MESSAGE            → the banner text that goes with it (empty = unchanged)
# It runs after the new pages are live, so the link it gives always works.
set -euo pipefail
say() { echo "$1"; if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >> "$GITHUB_STEP_SUMMARY"; fi; }
[ -n "${SUPABASE_DB_URL:-}" ] || { say "The release can't move without the SUPABASE_DB_URL secret (see PUBLISHING.md)."; exit 1; }
command -v psql >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq postgresql-client >/dev/null; }
ADV="${ALPHA_ROUND:-false}"; CH="${CHANNEL:-keep}"; MSG="${MESSAGE:-}"; BASE="${BASE_URL:-}"; BASE="${BASE%/}"
case "$CH" in keep|alpha|beta|public) ;; *) say "Unknown channel: $CH"; exit 1 ;; esac
[ "$(psql "$SUPABASE_DB_URL" -X -q -At -c "select to_regclass('public.release_state') is not null" 2>/dev/null)" = "t" ] || { say "The release row is missing (or the database can't be reached): run the database updates first."; exit 1; }
# moving the round forward is safe only when /alpha/ already serves the next round's build: a build treats any newer round as
# "a new build is out" and asks testers to leave it, so moving past the live build would send testers to the build they're on
if [ "$ADV" = "true" ]; then
  cur="$(psql "$SUPABASE_DB_URL" -X -q -At -c "select alpha_gen from public.release_state where id = 1")"; next=$((cur + 1))
  if [ -z "${ALPHA_BUILD_GEN:-}" ]; then say "The Alpha round stays at $cur: no Alpha build was published this time. Publish the round-$next Alpha build in alpha/ and run again."; exit 1; fi
  if [ "$ALPHA_BUILD_GEN" != "$next" ]; then say "The Alpha round stays at $cur: the Alpha build at /alpha/ is round $ALPHA_BUILD_GEN, and moving to round $next would ask its testers to leave it. Publish the round-$next Alpha build first."; exit 1; fi
fi
LINK=""; if [ -n "$BASE" ]; then if [ "$ADV" = "true" ]; then LINK="$BASE/alpha/"; elif [ "$CH" != "keep" ]; then LINK="$BASE/"; fi; fi
row="$(psql "$SUPABASE_DB_URL" -X -q -v ON_ERROR_STOP=1 -At -F ' | ' -v adv="$ADV" -v ch="$CH" -v msg="$MSG" -v link="$LINK" <<'SQL'
update public.release_state set
  alpha_gen = case when :'adv' = 'true' then least(999, alpha_gen + 1) else alpha_gen end,
  channel = case when :'ch' in ('alpha', 'beta', 'public') then :'ch' else channel end,
  message = case when :'msg' <> '' then left(btrim(:'msg'), 280) else message end,
  url = case when :'link' <> '' then :'link' else url end,
  updated_at = now()
where id = 1
returning channel, alpha_gen, url, message;
SQL
)"
[ -n "$row" ] || { say "The release row is missing: run the database updates first."; exit 1; }
say "Release now: $row"
