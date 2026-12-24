#!/bin/sh
# Applies the migrations to an empty Postgres and runs the SQL tests. Connects with the usual
# PGHOST, PGPORT, PGUSER and PGDATABASE, as a superuser. pg_cron isn't in a plain Postgres, so the
# line that turns it on is left out and setup.sql stands in for its schedule.
set -eu
here=$(dirname "$0")
psql="psql -X -q -v ON_ERROR_STOP=1"
$psql -f "$here/setup.sql"
for migration in "$here"/../migrations/*.sql; do
  # The sessions migration goes onto a database with phase 1's reports in it.
  case $migration in *_stats_sessions.sql) $psql -f "$here/before_sessions.sql" ;; esac
  grep -v '^create extension if not exists pg_cron' "$migration" | $psql
done
# The rows the app's tests and the function's share, so the database takes that shape too.
$psql -v fixture="$(cat "$here/../functions/ingest/testdata/rows.json")" -f "$here/ingest_stats_test.sql"
