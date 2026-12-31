#!/usr/bin/env bash
# sapphirekeep · run the database updates Supabase hasn't recorded yet (3.24.5)
# Each update in supabase/migrations records itself in public.sk_migrations. This runs, in order, only the ones that
# aren't recorded, each in one transaction (an update that fails changes nothing), then the seed (safe to run again).
# If the database can't be reached, it stops: it never guesses that nothing has run.
# SUPABASE_DB_URL: Supabase → Connect → Session pooler (port 5432; GitHub's runners reach IPv4 only).
set -euo pipefail
DIR="${MIGRATIONS_DIR:-supabase/migrations}"
say() { echo "$1"; if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >> "$GITHUB_STEP_SUMMARY"; fi; }
if [ -z "${SUPABASE_DB_URL:-}" ]; then
  say "Database updates skipped: add the SUPABASE_DB_URL secret to run them on publish (see PUBLISHING.md)."
  exit 0
fi
# Tidy what was pasted (3.25): spaces and line breaks around it, quotes around it, a leading "psql". The value itself is never printed.
url="$(printf '%s' "$SUPABASE_DB_URL" | tr -d '\r\n')"
url="${url#"${url%%[![:space:]]*}"}"; url="${url%"${url##*[![:space:]]}"}"
case "$url" in psql\ *) url="${url#psql }"; url="${url#"${url%%[![:space:]]*}"}" ;; esac
case "$url" in \"*\") url="${url:1:${#url}-2}" ;; \'*\') url="${url:1:${#url}-2}" ;; esac
[ -n "${GITHUB_ACTIONS:-}" ] && echo "::add-mask::$url"
case "$url" in
  postgres://*|postgresql://*) ;;
  *) say "SUPABASE_DB_URL isn't a connection address: it must start with postgresql://. Copy it from Supabase → Connect → Session pooler. Nothing was changed."; exit 1 ;;
esac
case "$url" in *'[YOUR-PASSWORD]'*|*'[YOUR_PASSWORD]'*) say "SUPABASE_DB_URL still has [YOUR-PASSWORD] in it: put your database password in its place (no brackets). Nothing was changed."; exit 1 ;; esac
hostpart="${url#*://}"; hostpart="${hostpart##*@}"; hostpart="${hostpart%%/*}"; hostpart="${hostpart%%\?*}"; host="${hostpart%%:*}"
case "$host" in db.*.supabase.co) say "SUPABASE_DB_URL is the Direct connection, which GitHub can't reach (IPv6 only). Use Supabase → Connect → Session pooler instead. Nothing was changed."; exit 1 ;; esac
command -v psql >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq postgresql-client >/dev/null; }
PSQL=(psql "$url" -X -v ON_ERROR_STOP=1 -q)
if ! err="$("${PSQL[@]}" -Atc 'select 1' 2>&1 >/dev/null)"; then
  case "$err" in
    *"password authentication failed"*) why="the password was refused. If you reset it, update the secret; if it has @, #, / or : in it, reset it to letters and numbers" ;;
    *"Tenant or user not found"*) why="the pooler doesn't know that user. Copy the whole Session pooler address again (the user looks like postgres.your-project-id)" ;;
    *"could not translate host name"*)
      tried="$(printf '%s' "$err" | sed -n 's/.*could not translate host name "\([^"]*\)".*/\1/p' | head -1)"
      if [ -n "$tried" ] && [ "$tried" != "$host" ]; then
        why="the address is broken by a character in the password (such as / # ? @ or :). Reset the database password to letters and numbers only, then paste the Session pooler address again"
      else
        why="the host name ($host) wasn't found. Copy the Session pooler address again from Supabase → Connect, without changing it"
      fi ;;
    *timeout*|*"timed out"*) why="the connection timed out (is the project paused?)" ;;
    *"invalid integer value"*|*"invalid percent-encoded"*|*"invalid URI"*|*"invalid connection option"*)
      why="the address is broken by a character in the password (such as / # ? @ % or :). Reset the database password to letters and numbers only, then paste the Session pooler address again" ;;
    *) why="the server answered: $(printf '%s' "$err" | head -1 | sed -e 's#postgres[a-z]*://[^ ]*#(address)#g' -e 's/"[^"]*"/(…)/g' | cut -c1-160)" ;;   # quoted values can hold pieces of the password: never printed
  esac
  say "Can't reach the database at $host: $why. Nothing was changed."; exit 1
fi
if [ "$("${PSQL[@]}" -Atc "select to_regclass('public.sk_migrations') is not null")" = "t" ]; then
  have=" $("${PSQL[@]}" -Atc "select coalesce(string_agg(version, ' '), '') from public.sk_migrations") "
else
  have=" "
fi
shopt -s nullglob
files=("$DIR"/[0-9][0-9][0-9][0-9]_*.sql)
[ ${#files[@]} -gt 0 ] || { say "No updates found in $DIR."; exit 1; }
ran=0
for f in "${files[@]}"; do
  base="$(basename "$f" .sql)"; v="${base:0:4}"
  case "$have" in *" $v "*) continue ;; esac
  echo "Running update $base"
  "${PSQL[@]}" --single-transaction -f "$f"
  # keep Supabase's own migration history (Database → Migrations) in step when it exists
  "${PSQL[@]}" -v name="sk_$base" -v body="$(cat "$f")" <<'SQL'
select to_regclass('supabase_migrations.schema_migrations') is not null as has \gset
\if :has
insert into supabase_migrations.schema_migrations (version, name, statements)
  select to_char(clock_timestamp() at time zone 'utc', 'YYYYMMDDHH24MISSMS'), :'name', array[:'body']
  where not exists (select 1 from supabase_migrations.schema_migrations where name = :'name');
\endif
SQL
  ran=$((ran + 1)); have="$have$v "
done
[ -f "$DIR/seed.sql" ] && "${PSQL[@]}" --single-transaction -f "$DIR/seed.sql"
want="$(for f in "${files[@]}"; do b="$(basename "$f")"; echo -n "${b:0:4} "; done)"
got="$("${PSQL[@]}" -Atc "select string_agg(version, ' ' order by version) || ' ' from public.sk_migrations")"
if [ "$got" != "$want" ]; then say "The database records [$got] but the repository has [$want]."; exit 1; fi
say "Database: $ran new update(s) run; all ${#files[@]} recorded (${want% })."
