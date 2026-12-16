-- Run by run.sh, against a database with the migrations applied, as a superuser.
\set ON_ERROR_STOP on
create function pg_temp.diag(stack_kb int default 0) returns jsonb language sql as $$
  select jsonb_build_object('type', 'diagnostic', 'day', current_date, 'app_version', '1.2.3', 'ios_major', 26,
    'iphone_family', 'iPhone17', 'kind', 'crash', 'exception_type', 1, 'exception_code', 0, 'signal', 11,
    'hang_length', null,
    'call_stack', case when stack_kb = 0 then null else jsonb_build_object('callStacks', (
      select jsonb_agg(md5(i::text || random()::text)) from generate_series(1, stack_kb * 1024 / 36) i)) end)
$$;
create function pg_temp.exits() returns jsonb language sql as $$
  select jsonb_build_object('type', 'daily_exits', 'day', current_date, 'app_version', '1.2.3', 'ios_major', 26,
    'iphone_family', 'iPhone17', 'background', '{"normal": 3, "abnormal": 0}'::jsonb, 'foreground', '{"normal": 1}'::jsonb)
$$;
create function pg_temp.check(got jsonb, want jsonb, what text) returns void language plpgsql as $$
begin
  if got is distinct from want then raise exception '%: got %, want %', what, got, want; end if;
end $$;

-- As the ingest function calls it, with the secret key's role: that role needs the tables as well as
-- the function, which runs as its caller. Whatever a project grants by default, it keeps select and insert.
set role service_role;
select public.ingest_stats(jsonb_build_array(
  jsonb_build_object('type', 'diagnostic', 'day', current_date, 'app_version', '1.2.3', 'ios_major', 26,
    'iphone_family', 'iPhone17', 'kind', 'crash'),
  jsonb_build_object('type', 'daily_exits', 'day', current_date, 'app_version', '1.2.3', 'ios_major', 26,
    'iphone_family', 'iPhone17', 'background', '{"normal": 1}'::jsonb, 'foreground', '{"normal": 1}'::jsonb)
)) as as_service_role \gset
reset role;
select pg_temp.check(:'as_service_role'::jsonb, '{"inserted": 2, "refused": 0, "capped": 0, "repeated": 0}', 'as service_role');
delete from public.diagnostics;
delete from public.daily_exits;

-- Good rows go in, and each bad one is refused on its own.
select pg_temp.check(public.ingest_stats(jsonb_build_array(
  pg_temp.diag(), pg_temp.exits(),
  pg_temp.diag() || '{"app_version": "1.2.3; drop table x"}',
  pg_temp.diag() || '{"type": "other"}',
  pg_temp.exits() || jsonb_build_object('day', current_date - 16),
  pg_temp.diag() || '{"day": "not a day"}',
  pg_temp.diag() || '{"ios_major": 25}')),
  '{"inserted": 2, "refused": 5, "capped": 0, "repeated": 0}', 'a mixed batch');

-- A stack too big for the table is left off, and the report kept.
do $$
declare
  big jsonb := pg_temp.diag() || jsonb_build_object('call_stack', jsonb_build_object('callStacks',
    (select jsonb_agg(md5(i::text || random()::text)) from generate_series(1, 2500) i)));
  before bigint := (select count(*) from public.diagnostics);
begin
  if pg_column_size(big -> 'call_stack') < 65536 then raise exception 'the test stack is too small'; end if;
  perform pg_temp.check(public.ingest_stats(jsonb_build_array(big)), '{"inserted": 1, "refused": 0, "capped": 0, "repeated": 0}', 'a big stack');
  if (select call_stack from public.diagnostics order by id desc limit 1) is not null
     or (select count(*) from public.diagnostics) <> before + 1 then
    raise exception 'the big stack was kept, or the report wasn''t';
  end if;
end $$;

-- More than 50 rows is no batch at all.
do $$ begin
  perform public.ingest_stats((select jsonb_agg(pg_temp.exits()) from generate_series(1, 51)));
  raise exception 'took 51 rows';
exception when raise_exception then
  if sqlerrm = 'took 51 rows' then raise; end if;
end $$;

-- Big crash reports stop at the day's 1 MB, and exits still go in.
do $$
declare
  result jsonb;
  inserted int := 0;
  capped int := 0;
begin
  for i in 1..3 loop
    result := public.ingest_stats((select jsonb_agg(pg_temp.diag(48)) from generate_series(1, 30)));
    inserted := inserted + (result ->> 'inserted')::int;
    capped := capped + (result ->> 'capped')::int;
  end loop;
  if capped = 0 or inserted + capped <> 90 then raise exception 'no cap on diagnostics: % in, % capped', inserted, capped; end if;
  if (select sum(pg_column_size(d.*) + 64) from public.diagnostics d) > 1024 * 1024 + 65536 + 64 then
    raise exception 'diagnostics passed their budget by more than a row';
  end if;
  perform pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.exits())),
    '{"inserted": 1, "refused": 0, "capped": 0, "repeated": 0}', 'exits beside full diagnostics');
  perform pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.diag())),
    '{"inserted": 0, "refused": 0, "capped": 1, "repeated": 0}', 'a small report once the day is full');
  -- A batch sent again is answered as in, full day or not, so the app doesn't keep it (#446).
  insert into public.ingest_tokens (token_hash) values (decode(repeat('e', 64), 'hex'));
  perform pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.diag()), repeat('e', 64)),
    '{"inserted": 0, "refused": 0, "capped": 0, "repeated": 1}', 'a batch sent again once the day is full');
  delete from public.ingest_tokens;
end $$;

-- Exits stop at the day's 256 KB, counting 64 bytes a row beside its own size.
do $$
declare
  result jsonb;
  capped int := 0;
begin
  for i in 1..200 loop
    result := public.ingest_stats((select jsonb_agg(pg_temp.exits()) from generate_series(1, 50)));
    capped := capped + (result ->> 'capped')::int;
  end loop;
  if capped = 0 then raise exception 'no cap on exits'; end if;
  if (select sum(pg_column_size(e.*) + 64) from public.daily_exits e) > 256 * 1024 + 1024 then
    raise exception 'exits passed their budget by more than a row';
  end if;
end $$;

-- A new day starts a new budget.
update public.diagnostics set received = current_date - 1;
update public.daily_exits set received = current_date - 1;
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.diag(48), pg_temp.exits())),
  '{"inserted": 2, "refused": 0, "capped": 0, "repeated": 0}', 'the next day');

-- A batch sent again with its token, after the answer was lost (#446), goes in once. The token's
-- SHA-256 is all the server keeps, in a table of its own, and only once a row of its batch went in.
truncate public.diagnostics, public.daily_exits;
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.diag(), pg_temp.exits()), repeat('a', 64)),
  '{"inserted": 2, "refused": 0, "capped": 0, "repeated": 0}', 'a batch with a token');
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.diag(), pg_temp.exits()), repeat('a', 64)),
  '{"inserted": 0, "refused": 0, "capped": 0, "repeated": 2}', 'the same batch again');
-- A retry can carry fewer rows, after some expired on the iPhone: still nothing goes in.
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.diag()), repeat('a', 64)),
  '{"inserted": 0, "refused": 0, "capped": 0, "repeated": 1}', 'what was left of the batch');
-- Rows just like those, from another batch, are other reports.
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.diag(), pg_temp.exits()), repeat('b', 64)),
  '{"inserted": 2, "refused": 0, "capped": 0, "repeated": 0}', 'the same rows with another token');
-- Without a token, as 1.15.2 sends, every batch goes in, and leaves no token behind.
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.diag())),
  '{"inserted": 1, "refused": 0, "capped": 0, "repeated": 0}', 'no token');
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.diag()), null),
  '{"inserted": 1, "refused": 0, "capped": 0, "repeated": 0}', 'no token, again');
select pg_temp.check(to_jsonb((select count(*) from public.diagnostics)), '4', 'diagnostics kept');
select pg_temp.check(to_jsonb((select count(*) from public.ingest_tokens)), '2', 'tokens kept');
-- A batch of which nothing went in leaves no token, so its retry is taken as new.
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.diag() || '{"ios_major": 25}'), repeat('c', 64)),
  '{"inserted": 0, "refused": 1, "capped": 0, "repeated": 0}', 'a batch that all was refused');
select pg_temp.check(to_jsonb((select count(*) from public.ingest_tokens)), '2', 'no token for nothing taken');
-- Only a SHA-256 in hex is a token.
do $$ begin
  perform public.ingest_stats(jsonb_build_array(pg_temp.exits()), 'not a hash');
  raise exception 'took a token that isn''t a hash';
exception when raise_exception then
  if sqlerrm = 'took a token that isn''t a hash' then raise; end if;
end $$;
-- The token table holds the hash and the day it came, nothing else.
select pg_temp.check(to_jsonb(array(select column_name::text from information_schema.columns
  where table_schema = 'public' and table_name = 'ingest_tokens' order by ordinal_position)),
  '["token_hash", "received"]', 'the token table''s columns');
truncate public.diagnostics, public.daily_exits, public.ingest_tokens;

-- Only the secret key's role may call it, and nobody else reads the tables.
do $$
begin
  if has_function_privilege('anon', 'public.ingest_stats(jsonb, text)', 'execute')
     or has_function_privilege('authenticated', 'public.ingest_stats(jsonb, text)', 'execute')
     or not has_function_privilege('service_role', 'public.ingest_stats(jsonb, text)', 'execute') then
    raise exception 'wrong execute grants';
  end if;
  -- The one-argument function is gone, so a call without a token isn't ambiguous.
  if to_regprocedure('public.ingest_stats(jsonb)') is not null then
    raise exception 'ingest_stats(jsonb) is still there';
  end if;
  if has_table_privilege('anon', 'public.diagnostics', 'select')
     or has_table_privilege('anon', 'public.daily_exits', 'insert') then
    raise exception 'anon can reach a table';
  end if;
  if has_table_privilege('anon', 'public.ingest_tokens', 'select') or has_table_privilege('authenticated', 'public.ingest_tokens', 'insert') then
    raise exception 'anon or authenticated can reach the tokens';
  end if;
  -- The secret key's role reads (for the day's cap) and adds, nothing more.
  if has_table_privilege('service_role', 'public.diagnostics', 'update, delete, truncate, references, trigger')
     or has_table_privilege('service_role', 'public.daily_exits', 'update, delete, truncate, references, trigger')
     or has_table_privilege('service_role', 'public.ingest_tokens', 'update, delete, truncate, references, trigger')
     or not has_table_privilege('service_role', 'public.ingest_tokens', 'select, insert') then
    raise exception 'service_role can do more than read and add';
  end if;
end $$;

-- Nobody but the maintainer reads the weekly views either.
do $$
begin
  if has_schema_privilege('anon', 'analysis', 'usage') or has_schema_privilege('authenticated', 'analysis', 'usage') then
    raise exception 'anon or authenticated can use the analysis schema';
  end if;
end $$;

-- A week with fewer than 5 reports of a kind isn't shown, so no week stands out as one person's.
truncate public.diagnostics, public.daily_exits;
insert into public.diagnostics (day, app_version, ios_major, iphone_family, kind)
select current_date, '1.2.3', 26, 'iPhone17', 'crash' from generate_series(1, 4);
insert into public.daily_exits (day, app_version, ios_major, iphone_family, background, foreground)
select current_date, '1.2.3', 26, 'iPhone17', '{"abnormal": 1}', '{"abnormal": 0}' from generate_series(1, 4);
select pg_temp.check(to_jsonb((select count(*) from analysis.diagnostics_by_week)), '0', '4 crashes in a week');
select pg_temp.check(to_jsonb((select count(*) from analysis.exits_by_week)), '0', '4 days of exits in a week');
insert into public.diagnostics (day, app_version, ios_major, iphone_family, kind)
values (current_date, '1.2.3', 26, 'iPhone17', 'crash');
insert into public.daily_exits (day, app_version, ios_major, iphone_family, background, foreground)
values (current_date, '1.2.3', 26, 'iPhone17', '{"abnormal": 1}', '{"abnormal": 0}');
select pg_temp.check(to_jsonb((select reports from analysis.diagnostics_by_week)), '5', '5 crashes in a week');
select pg_temp.check(to_jsonb((select abnormal from analysis.exits_by_week)), '5', '5 days of exits in a week');

-- Every night, crash reports past 90 days and exits past 180 go, and nothing newer.
truncate public.diagnostics, public.daily_exits;
insert into public.diagnostics (day, app_version, ios_major, iphone_family, kind)
select current_date - age, '1.2.3', 26, 'iPhone17', 'crash' from unnest(array[91, 90, 0]) age;
insert into public.daily_exits (day, app_version, ios_major, iphone_family, background, foreground)
select current_date - age, '1.2.3', 26, 'iPhone17', '{}', '{}' from unnest(array[181, 180, 0]) age;
do $$
declare
  job cron.job;
begin
  select * into strict job from cron.job where jobname = 'stats-retention';
  if job.schedule <> '17 3 * * *' then raise exception 'retention runs at %', job.schedule; end if;
  execute job.command;
end $$;
select pg_temp.check(to_jsonb(array(select current_date - day from public.diagnostics order by day)), '[90, 0]', 'crash reports kept');
select pg_temp.check(to_jsonb(array(select current_date - day from public.daily_exits order by day)), '[180, 0]', 'exits kept');

-- Tokens go after 17 days: by then the rows of their batch are past the 15 days a row's day may be
-- behind, so a retry that late is refused anyway.
insert into public.ingest_tokens (token_hash, received)
select sha256(age::text::bytea), current_date - age from unnest(array[18, 17, 0]) age;
do $$
declare
  job cron.job;
begin
  select * into strict job from cron.job where jobname = 'stats-token-retention';
  execute job.command;
end $$;
select pg_temp.check(to_jsonb(array(select current_date - received from public.ingest_tokens order by received)), '[17, 0]', 'tokens kept');

\echo 'ingest_stats: all passed'
