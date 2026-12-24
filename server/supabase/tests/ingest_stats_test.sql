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

-- The sessions migration left what phase 1 had taken in as it was.
do $$ begin
  if exists (table phase1.diagnostics except table public.diagnostics)
     or exists (table phase1.daily_exits except table public.daily_exits)
     or exists (table phase1.ingest_tokens except table public.ingest_tokens)
     or (select count(*) from public.diagnostics) <> 1 or (select count(*) from public.daily_exits) <> 1
     or (select count(*) from public.ingest_tokens) <> 1 then
    raise exception 'the upgrade changed what was there';
  end if;
end $$;
delete from public.diagnostics;
delete from public.daily_exits;
delete from public.ingest_tokens;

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

-- Sharing sessions and daily rows (#430, phase 2).

create function pg_temp.session(extra jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('type', 'session', 'day', current_date, 'app_version', '1.2.3', 'ios_major', 26,
    'iphone_family', 'iPhone17', 'length', '30m-2h', 'end_reason', 'hotspot_off', 'devices_peak', '2', 'drops', 2,
    'drops_in_call', 1, 'drops_in_background', 1, 'audio_interruptions', 1, 'keepalive_failed', false,
    'server_restarts', 0, 'handshakes_rejected', false, 'tcp_failed_share', 'lt1', 'udp_send_failed', false,
    'proxy_used', false, 'ipv6_only', false, 'vpn_rule', true, 'dns', 'cloudflare', 'data', '1-10g') || extra
$$;
create function pg_temp.day_row(extra jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('type', 'day', 'day', current_date, 'app_version', '1.2.3', 'ios_major', 26,
    'iphone_family', 'iPhone17', 'devices_set_up', '3-5', 'days_until_expiry', '4-7') || extra
$$;
-- One row, taken or refused.
create function pg_temp.takes(r jsonb, want boolean, what text) returns void language plpgsql as $$
begin
  perform pg_temp.check(public.ingest_stats(jsonb_build_array(r)),
    jsonb_build_object('inserted', want::int, 'refused', (not want)::int, 'capped', 0, 'repeated', 0),
    what || ' ' || r::text);
end $$;
truncate public.diagnostics, public.daily_exits, public.sessions, public.days, public.ingest_tokens;

-- The shared fixture's rows, dated today, go in as service_role, every field to the column of its name.
select jsonb_agg(value || jsonb_build_object('day', current_date)) as fixture_rows
  from jsonb_array_elements(:'fixture'::jsonb -> 'rows') \gset
set role service_role;
select public.ingest_stats(:'fixture_rows'::jsonb) as fixture_result \gset
reset role;
select pg_temp.check(:'fixture_result'::jsonb, '{"inserted": 2, "refused": 0, "capped": 0, "repeated": 0}', 'the fixture');
select pg_temp.check((select to_jsonb(s.*) - 'id' - 'received' from public.sessions s),
  (:'fixture_rows'::jsonb -> 0) - 'type', 'the fixture''s session as stored');
select pg_temp.check((select to_jsonb(d.*) - 'id' - 'received' from public.days d),
  (:'fixture_rows'::jsonb -> 1) - 'type', 'the fixture''s day row as stored');

-- No two yes-or-noes or counts land in each other's column.
do $$
declare
  flags constant text[] := array['keepalive_failed', 'handshakes_rejected', 'udp_send_failed', 'proxy_used', 'ipv6_only', 'vpn_rule'];
  flag text;
  only_one jsonb;
  stored jsonb;
  row jsonb;
begin
  foreach flag in array flags loop
    select jsonb_object_agg(f, f = flag) into only_one from unnest(flags) f;
    row := pg_temp.session(only_one || '{"drops": 9, "drops_in_call": 3, "drops_in_background": 4,
      "audio_interruptions": 5, "server_restarts": 6}');
    truncate public.sessions;
    perform pg_temp.takes(row, true, flag);
    select to_jsonb(s.*) - 'id' - 'received' into stored from public.sessions s;
    perform pg_temp.check(stored, row - 'type', 'only ' || flag);
  end loop;
end $$;

-- Every word the app sends is taken, and no other.
do $$
declare
  buckets constant jsonb := '["0", "1", "2", "3-5", "6+"]';
  key text;
  words jsonb;
  word jsonb;
begin
  for key, words in select * from jsonb_each(jsonb_build_object(
    'length', '["lt5m", "5-30m", "30m-2h", "2-6h", "gt6h"]'::jsonb,
    'end_reason', '["hotspot_off", "idle", "low_battery", "unplugged", "by_you", "ios_ended", "crash", "unknown"]'::jsonb,
    'devices_peak', buckets,
    'tcp_failed_share', '["none", "lt1", "1-10", "gt10"]'::jsonb,
    'dns', '["cloudflare", "cloudflare_malware", "quad9", "adguard", "controld", "other"]'::jsonb,
    'data', '["lt1g", "1-10g", "10-50g", "gt50g"]'::jsonb)) loop
    for word in select * from jsonb_array_elements(words) loop
      perform pg_temp.takes(pg_temp.session(jsonb_build_object(key, word)), true, key);
    end loop;
    perform pg_temp.takes(pg_temp.session(jsonb_build_object(key, 'nope')), false, key);
    perform pg_temp.takes(pg_temp.session(jsonb_build_object(key, '')), false, key);
  end loop;
  for key, words in select * from jsonb_each(jsonb_build_object(
    'devices_set_up', buckets,
    'days_until_expiry', '["0-1", "2-3", "4-7", "gt7", "unknown"]'::jsonb)) loop
    for word in select * from jsonb_array_elements(words) loop
      perform pg_temp.takes(pg_temp.day_row(jsonb_build_object(key, word)), true, key);
    end loop;
    perform pg_temp.takes(pg_temp.day_row(jsonb_build_object(key, 'nope')), false, key);
  end loop;
end $$;

-- Counts are 0 to 50, and drops in a call or in the background no more than the drops.
do $$
declare
  base constant jsonb := '{"drops": 50, "drops_in_call": 0, "drops_in_background": 0}';
  none constant jsonb := '{"drops": 0, "drops_in_call": 0, "drops_in_background": 0}';
  key text;
begin
  foreach key in array array['drops', 'drops_in_call', 'drops_in_background', 'audio_interruptions', 'server_restarts'] loop
    perform pg_temp.takes(pg_temp.session((case key when 'drops' then none else base end) || jsonb_build_object(key, 0)), true, key);
    perform pg_temp.takes(pg_temp.session(base || jsonb_build_object(key, 50)), true, key);
    perform pg_temp.takes(pg_temp.session(base || jsonb_build_object(key, -1)), false, key);
    perform pg_temp.takes(pg_temp.session(base || jsonb_build_object(key, 51)), false, key);
    perform pg_temp.takes(pg_temp.session(base || jsonb_build_object(key, 100000)), false, key);
  end loop;
  perform pg_temp.takes(pg_temp.session('{"drops": 3, "drops_in_call": 3, "drops_in_background": 3}'), true, 'all drops');
  perform pg_temp.takes(pg_temp.session('{"drops": 3, "drops_in_call": 4, "drops_in_background": 0}'), false, 'more in calls');
  perform pg_temp.takes(pg_temp.session('{"drops": 3, "drops_in_call": 0, "drops_in_background": 4}'), false, 'more in background');
end $$;

-- A field left out, or from outside the app's sources and days, refuses the row.
do $$
declare
  full_row jsonb;
  key text;
  change jsonb;
begin
  foreach full_row in array array[pg_temp.session(), pg_temp.day_row()] loop
    for key in select jsonb_object_keys(full_row) loop
      perform pg_temp.takes(full_row - key, false, 'without ' || key);
    end loop;
    foreach change in array array['{"app_version": "1.2.3 (4)"}', '{"ios_major": 25}', '{"ios_major": 41}',
      '{"iphone_family": "iPhone17,1"}', jsonb_build_object('day', current_date - 16),
      jsonb_build_object('day', current_date + 2)]::jsonb[] loop
      perform pg_temp.takes(full_row || change, false, 'source');
    end loop;
    perform pg_temp.takes(full_row || '{"iphone_family": "other"}', true, 'another family');
  end loop;
  perform pg_temp.takes(pg_temp.session('{"keepalive_failed": "maybe"}'), false, 'not a boolean');
end $$;

-- A bad row is refused on its own, and a batch with its token goes in once.
truncate public.sessions, public.days;
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.session(), pg_temp.session('{"dns": "8.8.8.8"}'),
    pg_temp.day_row(), pg_temp.diag(), pg_temp.exits()), repeat('d', 64)),
  '{"inserted": 4, "refused": 1, "capped": 0, "repeated": 0}', 'all four kinds');
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.session(), pg_temp.day_row()), repeat('d', 64)),
  '{"inserted": 0, "refused": 0, "capped": 0, "repeated": 2}', 'a session and a day row sent again');

-- Sessions stop at the day's 256 KB and day rows at 128 KB, counting 80 bytes a row beside its own
-- size, and neither holds back the other or the reports of phase 1.
truncate public.diagnostics, public.daily_exits, public.sessions, public.days, public.ingest_tokens;
do $$
declare
  -- The longest words, for the most a row can cost.
  longest constant jsonb := '{"app_version": "999.999.999", "iphone_family": "iPhone99", "length": "30m-2h",
    "end_reason": "hotspot_off", "devices_peak": "3-5", "dns": "cloudflare_malware", "tcp_failed_share": "none", "data": "10-50g"}';
  result jsonb;
  inserted int := 0;
  capped int := 0;
  bytes bigint;
  largest int;
begin
  for i in 1..40 loop
    result := public.ingest_stats((select jsonb_agg(pg_temp.session(longest)) from generate_series(1, 50)));
    inserted := inserted + (result ->> 'inserted')::int;
    capped := capped + (result ->> 'capped')::int;
  end loop;
  select sum(pg_column_size(s.*) + 80), max(pg_column_size(s.*) + 80) into bytes, largest from public.sessions s;
  if capped = 0 or inserted + capped <> 2000 then raise exception 'no cap on sessions: % in, % capped', inserted, capped; end if;
  if largest >= 256 then raise exception 'a session costs % bytes', largest; end if;
  if bytes < 256 * 1024 or bytes >= 256 * 1024 + largest then raise exception 'sessions stopped at % bytes', bytes; end if;
  raise notice 'sessions: % a day, % bytes each at most', inserted, largest;

  perform pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.day_row(), pg_temp.diag(), pg_temp.exits())),
    '{"inserted": 3, "refused": 0, "capped": 0, "repeated": 0}', 'the rest beside full sessions');
  truncate public.days;

  inserted := 0;
  capped := 0;
  for i in 1..30 loop
    result := public.ingest_stats((select jsonb_agg(pg_temp.day_row('{"app_version": "999.999.999", "days_until_expiry": "unknown"}'))
      from generate_series(1, 50)));
    inserted := inserted + (result ->> 'inserted')::int;
    capped := capped + (result ->> 'capped')::int;
  end loop;
  select sum(pg_column_size(d.*) + 80), max(pg_column_size(d.*) + 80) into bytes, largest from public.days d;
  if capped = 0 or inserted + capped <> 1500 then raise exception 'no cap on day rows: % in, % capped', inserted, capped; end if;
  if largest >= 256 then raise exception 'a day row costs % bytes', largest; end if;
  if bytes < 128 * 1024 or bytes >= 128 * 1024 + largest then raise exception 'day rows stopped at % bytes', bytes; end if;
  raise notice 'day rows: % a day, % bytes each at most', inserted, largest;
end $$;
-- The budget is for the day a row came, not the day it's about.
update public.sessions set day = current_date - 3;
update public.days set day = current_date - 3;
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.session(), pg_temp.day_row())),
  '{"inserted": 0, "refused": 0, "capped": 2, "repeated": 0}', 'full for today');
update public.sessions set received = current_date - 1;
update public.days set received = current_date - 1;
select pg_temp.check(public.ingest_stats(jsonb_build_array(pg_temp.session(), pg_temp.day_row())),
  '{"inserted": 2, "refused": 0, "capped": 0, "repeated": 0}', 'the next day''s budget');

-- The new tables' columns: a random id that gives no order, the day it came, and the row's fields.
select pg_temp.check(to_jsonb(array(select column_name || ' ' || data_type from information_schema.columns
  where table_schema = 'public' and table_name = 'sessions' and column_name in ('id', 'received', 'day') order by ordinal_position)),
  '["id uuid", "received date", "day date"]', 'sessions'' id and dates');
select pg_temp.check(to_jsonb((select count(*) from information_schema.columns
  where table_schema = 'public' and table_name in ('sessions', 'days')
    and (is_identity = 'YES' or data_type like 'timestamp%' or column_default like 'nextval%'))), '0', 'no order or time kept');

-- Each role and each privilege on its own: a list of privileges is true if any one is held.
do $$
declare
  relation text;
  role text;
  privilege text;
  want boolean;
  got boolean;
begin
  foreach relation in array array['public.diagnostics', 'public.daily_exits', 'public.ingest_tokens', 'public.sessions',
    'public.days', 'analysis.diagnostics_by_week', 'analysis.exits_by_week', 'analysis.sessions_by_week', 'analysis.days_by_week'] loop
    foreach role in array array['public', 'anon', 'authenticated', 'service_role'] loop
      foreach privilege in array array['select', 'insert', 'update', 'delete', 'truncate', 'references', 'trigger'] loop
        want := role = 'service_role' and relation like 'public.%' and privilege in ('select', 'insert');
        got := has_table_privilege(role, relation, privilege);
        if got <> want then raise exception '% on % for %: %', privilege, relation, role, got; end if;
      end loop;
    end loop;
  end loop;
  foreach role in array array['public', 'anon', 'authenticated', 'service_role'] loop
    if has_function_privilege(role, 'public.ingest_stats(jsonb, text)', 'execute') <> (role = 'service_role') then
      raise exception 'wrong execute grant for %', role;
    end if;
    if has_schema_privilege(role, 'analysis', 'usage') then raise exception '% can use the analysis schema', role; end if;
  end loop;
end $$;
-- Row-level security on every table, with no policy, so only the secret key's role gets past it.
select pg_temp.check(to_jsonb(array(select relname::text from pg_class
  where relnamespace = 'public'::regnamespace and relkind = 'r' and relrowsecurity order by 1)),
  '["daily_exits", "days", "diagnostics", "ingest_tokens", "sessions"]', 'row-level security');
select pg_temp.check(to_jsonb((select count(*) from pg_policies)), '0', 'no policies');
-- One ingest_stats, which runs as its caller with an empty search path.
select pg_temp.check((select jsonb_agg(jsonb_build_object('args', pg_get_function_identity_arguments(oid),
    'definer', prosecdef, 'config', to_jsonb(proconfig))) from pg_proc where proname = 'ingest_stats'),
  '[{"args": "batch jsonb, token_sha256 text", "definer": false, "config": ["search_path=\"\""]}]', 'the function');
-- The views run as whoever reads them, and there's none that counts installs.
select pg_temp.check(to_jsonb(array(select c.relname::text from pg_class c
  where c.relnamespace = 'analysis'::regnamespace and 'security_invoker=true' = any (c.reloptions) order by 1)),
  '["days_by_week", "diagnostics_by_week", "exits_by_week", "sessions_by_week"]', 'the views');

-- A week with fewer than 5 sessions of a version and end, or day rows of a version, isn't shown.
truncate public.sessions, public.days;
select public.ingest_stats((select jsonb_agg(pg_temp.session()) from generate_series(1, 4))) as ignored \gset
select public.ingest_stats((select jsonb_agg(pg_temp.day_row()) from generate_series(1, 4))) as ignored \gset
select pg_temp.check(to_jsonb((select count(*) from analysis.sessions_by_week)), '0', '4 sessions in a week');
select pg_temp.check(to_jsonb((select count(*) from analysis.days_by_week)), '0', '4 day rows in a week');
select pg_temp.takes(pg_temp.session('{"keepalive_failed": true, "handshakes_rejected": true, "udp_send_failed": true,
  "tcp_failed_share": "gt10"}'), true, 'a fifth');
select pg_temp.takes(pg_temp.day_row(), true, 'a fifth');
select pg_temp.takes(pg_temp.session('{"end_reason": "ios_ended"}'), true, 'another end, alone');
select pg_temp.check((select jsonb_agg(to_jsonb(v.*) - 'week') from analysis.sessions_by_week v),
  '[{"app_version": "1.2.3", "end_reason": "hotspot_off", "sessions": 5, "drops": 10, "drops_in_call": 5,
     "drops_in_background": 5, "audio_interruptions": 5, "server_restarts": 0, "keepalive_failed": 1,
     "handshakes_rejected": 1, "udp_send_failed": 1}]', '5 sessions in a week');
select pg_temp.check((select jsonb_agg(to_jsonb(v.*) - 'week') from analysis.days_by_week v),
  '[{"app_version": "1.2.3", "days": 5}]', '5 day rows in a week');

-- Sessions and day rows go 180 days after the day they're about, whenever they came.
truncate public.sessions, public.days;
select public.ingest_stats((select jsonb_agg(row) from (values (pg_temp.session()), (pg_temp.day_row())) rows(row),
  generate_series(1, 3))) as ignored \gset
-- Of each: one a day past 180 that came today, one 180 days old, and one of today that came long ago.
do $$
declare
  relation text;
begin
  foreach relation in array array['public.sessions', 'public.days'] loop
    execute format('with numbered as (select id, row_number() over () as n from %1$s)
      update %1$s t set day = current_date - (array[181, 180, 0])[n], received = current_date - (array[0, 0, 200])[n]
      from numbered where numbered.id = t.id', relation);
  end loop;
end $$;
do $$
declare
  job cron.job;
begin
  select * into strict job from cron.job where jobname = 'stats-sessions-retention';
  if job.schedule <> '21 3 * * *' then raise exception 'session retention runs at %', job.schedule; end if;
  execute job.command;
end $$;
select pg_temp.check(to_jsonb(array(select current_date - day from public.sessions order by day)), '[180, 0]', 'sessions kept');
select pg_temp.check(to_jsonb(array(select current_date - day from public.days order by day)), '[180, 0]', 'day rows kept');

\echo 'ingest_stats: all passed'
