-- Anonymous stats (#430, #431), phase 1: MetricKit's diagnostics and each day's exits.
--
-- Nobody reads or writes these tables through the API: row-level security is on with no policy,
-- and anon and authenticated have no grants. Only the ingest function writes, through
-- public.ingest_stats with the secret key, and only the maintainer reads, from the dashboard or SQL.
-- No column holds an address, a time finer than the day, or an ID of the iPhone.

create table public.diagnostics (
  id bigint generated always as identity primary key,
  -- The day it reached the server, for the per-day cap. The row's own day is `day`.
  received date not null default current_date,
  day date not null,
  app_version text not null check (app_version ~ '^\d{1,3}\.\d{1,3}(\.\d{1,3})?$'),
  ios_major smallint not null check (ios_major between 26 and 40),
  iphone_family text not null check (iphone_family ~ '^iPhone\d{1,2}$' or iphone_family = 'other'),
  kind text not null check (kind in ('crash', 'hang', 'cpu', 'disk_write', 'launch')),
  exception_type int,
  exception_code bigint,
  signal int,
  hang_length text check (hang_length in ('lt1s', '1-3s', '3-10s', 'gt10s')),
  call_stack jsonb check (call_stack is null or (jsonb_typeof(call_stack) = 'object' and pg_column_size(call_stack) < 65536))
);

create table public.daily_exits (
  id bigint generated always as identity primary key,
  received date not null default current_date,
  day date not null,
  app_version text not null check (app_version ~ '^\d{1,3}\.\d{1,3}(\.\d{1,3})?$'),
  ios_major smallint not null check (ios_major between 26 and 40),
  iphone_family text not null check (iphone_family ~ '^iPhone\d{1,2}$' or iphone_family = 'other'),
  background jsonb not null check (jsonb_typeof(background) = 'object'),
  foreground jsonb not null check (jsonb_typeof(foreground) = 'object')
);

create index diagnostics_received_version on public.diagnostics (received, app_version);
create index daily_exits_received_version on public.daily_exits (received, app_version);
create index diagnostics_day on public.diagnostics (day);
create index daily_exits_day on public.daily_exits (day);

alter table public.diagnostics enable row level security;
alter table public.daily_exits enable row level security;
revoke all on table public.diagnostics from anon, authenticated;
revoke all on table public.daily_exits from anon, authenticated;

-- Adds a batch the ingest function already checked. Checked again here, row by row: a row the
-- tables refuse is skipped, not the batch. At most 20,000 rows a day per app version and 100,000 a
-- day in all, since the version is the sender's to say, so a flood with the public key can't fill the
-- database. Batches go in one at a time, so two at once can't both slip under a cap. Returns how
-- many went in, were refused and were capped.
create function public.ingest_stats(batch jsonb)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  r jsonb;
  inserted int := 0;
  refused int := 0;
  capped int := 0;
  cap constant int := 20000;
  total_cap constant int := 100000;
  total int;
  version text;
  counted_version text;
  counted int := 0;
begin
  if jsonb_typeof(batch) <> 'array' or jsonb_array_length(batch) > 50 then
    raise exception 'a batch is an array of at most 50 rows';
  end if;
  -- Held until this call's transaction ends: the counts below stay true while it inserts.
  perform pg_advisory_xact_lock(hashtext('public.ingest_stats'));
  select (select count(*) from public.diagnostics where received = current_date)
       + (select count(*) from public.daily_exits where received = current_date)
    into total;
  for r in select value from jsonb_array_elements(batch) loop
    version := r ->> 'app_version';
    if version is distinct from counted_version then
      select (select count(*) from public.diagnostics d where d.received = current_date and d.app_version = version)
           + (select count(*) from public.daily_exits e where e.received = current_date and e.app_version = version)
        into counted;
      counted_version := version;
    end if;
    if counted >= cap or total >= total_cap then
      capped := capped + 1;
      continue;
    end if;
    begin
      if (r ->> 'day')::date not between current_date - 15 and current_date + 1 then
        raise check_violation;
      end if;
      if r ->> 'type' = 'diagnostic' then
        insert into public.diagnostics (day, app_version, ios_major, iphone_family, kind, exception_type, exception_code, signal, hang_length, call_stack)
        values ((r ->> 'day')::date, version, (r ->> 'ios_major')::smallint, r ->> 'iphone_family', r ->> 'kind',
                (r ->> 'exception_type')::int, (r ->> 'exception_code')::bigint, (r ->> 'signal')::int, r ->> 'hang_length',
                nullif(r -> 'call_stack', 'null'::jsonb));
      elsif r ->> 'type' = 'daily_exits' then
        insert into public.daily_exits (day, app_version, ios_major, iphone_family, background, foreground)
        values ((r ->> 'day')::date, version, (r ->> 'ios_major')::smallint, r ->> 'iphone_family', r -> 'background', r -> 'foreground');
      else
        raise check_violation;
      end if;
      inserted := inserted + 1;
      counted := counted + 1;
      total := total + 1;
    exception when check_violation or not_null_violation or invalid_text_representation or numeric_value_out_of_range
                   or invalid_datetime_format or datetime_field_overflow then
      refused := refused + 1;
    end;
  end loop;
  return jsonb_build_object('inserted', inserted, 'refused', refused, 'capped', capped);
end;
$$;

revoke all on function public.ingest_stats(jsonb) from public, anon, authenticated;
grant execute on function public.ingest_stats(jsonb) to service_role;

-- What's kept, and for how long: crash reports 90 days, the rest 180. Every night.
create extension if not exists pg_cron with schema pg_catalog;
select cron.schedule('stats-retention', '17 3 * * *', $job$
  delete from public.diagnostics where day < current_date - 90;
  delete from public.daily_exits where day < current_date - 180;
$job$);

-- For reading, in a schema the API doesn't serve. A group under 5 rows isn't shown, so no week
-- stands out as one person's.
create schema analysis;
revoke all on schema analysis from public, anon, authenticated;

create view analysis.diagnostics_by_week with (security_invoker = true) as
select date_trunc('week', day)::date as week, app_version, kind, count(*) as reports
from public.diagnostics
group by 1, 2, 3
having count(*) >= 5;

create view analysis.exits_by_week with (security_invoker = true) as
select date_trunc('week', day)::date as week, app_version,
       count(*) as days,
       sum((background ->> 'abnormal')::int + (foreground ->> 'abnormal')::int) as abnormal,
       sum((background ->> 'watchdog')::int + (foreground ->> 'watchdog')::int) as watchdog,
       sum((background ->> 'memory_limit')::int + (foreground ->> 'memory_limit')::int) as memory_limit,
       sum((background ->> 'memory_pressure')::int) as memory_pressure,
       sum((background ->> 'cpu_limit')::int) as cpu_limit,
       sum((background ->> 'task_assertion_timeout')::int) as task_assertion_timeout,
       sum((background ->> 'suspended_with_locked_file')::int) as suspended_with_locked_file
from public.daily_exits
group by 1, 2
having count(*) >= 5;
