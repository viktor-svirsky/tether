-- Run by run.sh just before the sessions migration, against the database as phase 1 left it: reports
-- already in, kept aside to compare afterwards, and execute grants that drifted, which the migration
-- has to take back (create or replace keeps a function's grants).
select public.ingest_stats(jsonb_build_array(
  jsonb_build_object('type', 'diagnostic', 'day', current_date, 'app_version', '1.16.1', 'ios_major', 26,
    'iphone_family', 'iPhone17', 'kind', 'crash'),
  jsonb_build_object('type', 'daily_exits', 'day', current_date, 'app_version', '1.16.1', 'ios_major', 26,
    'iphone_family', 'iPhone17', 'background', '{"normal": 1}'::jsonb, 'foreground', '{"normal": 1}'::jsonb)
), repeat('9', 64));
create schema phase1;
create table phase1.diagnostics as table public.diagnostics;
create table phase1.daily_exits as table public.daily_exits;
create table phase1.ingest_tokens as table public.ingest_tokens;
grant execute on function public.ingest_stats(jsonb, text) to public, anon, authenticated;
