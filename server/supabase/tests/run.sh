#!/bin/sh
# Applies the migrations to an empty Postgres and runs the SQL tests. Connects with the usual
# PGHOST, PGPORT, PGUSER and PGDATABASE, as a superuser. pg_cron isn't in a plain Postgres, so the
# line that turns it on is left out and setup.sql stands in for its schedule.
set -eu
here=$(dirname "$0")
psql="psql -X -q -v ON_ERROR_STOP=1"
$psql -f "$here/setup.sql"
for migration in "$here"/../migrations/*.sql; do
  grep -v '^create extension if not exists pg_cron' "$migration" | $psql
done
$psql -f "$here/ingest_stats_test.sql"
