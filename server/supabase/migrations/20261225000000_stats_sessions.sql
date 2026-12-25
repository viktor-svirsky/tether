-- Anonymous stats (#430, #431), phase 2: a summary of each sharing session and one row a day that
-- Tether runs. As phase 1's tables, nobody reads or writes them through the API, and no column holds
-- an address, a time finer than the day, or an ID of the iPhone or of the install. Their ids are
-- random, not counted, so they don't show which rows came in one batch.

create table public.sessions (
  id uuid primary key default gen_random_uuid(),
  received date not null default current_date,
  day date not null,
  app_version text not null check (app_version ~ '^\d{1,3}\.\d{1,3}(\.\d{1,3})?$'),
  ios_major smallint not null check (ios_major between 26 and 40),
  iphone_family text not null check (iphone_family ~ '^iPhone\d{1,2}$' or iphone_family = 'other'),
  length text not null check (length in ('lt5m', '5-30m', '30m-2h', '2-6h', 'gt6h')),
  end_reason text not null check (end_reason in
    ('hotspot_off', 'idle', 'low_battery', 'unplugged', 'by_you', 'ios_ended', 'crash', 'unknown')),
  devices_peak text not null check (devices_peak in ('0', '1', '2', '3-5', '6+')),
  drops smallint not null check (drops between 0 and 50),
  drops_in_call smallint not null check (drops_in_call between 0 and 50),
  drops_in_background smallint not null check (drops_in_background between 0 and 50),
  audio_interruptions smallint not null check (audio_interruptions between 0 and 50),
  keepalive_failed boolean not null,
  server_restarts smallint not null check (server_restarts between 0 and 50),
  handshakes_rejected boolean not null,
  tcp_failed_share text not null check (tcp_failed_share in ('none', 'lt1', '1-10', 'gt10')),
  udp_send_failed boolean not null,
  proxy_used boolean not null,
  ipv6_only boolean not null,
  vpn_rule boolean not null,
  dns text not null check (dns in ('cloudflare', 'cloudflare_malware', 'quad9', 'adguard', 'controld', 'other')),
  data text not null check (data in ('lt1g', '1-10g', '10-50g', 'gt50g')),
  check (drops_in_call <= drops and drops_in_background <= drops)
);

create table public.days (
  id uuid primary key default gen_random_uuid(),
  received date not null default current_date,
  day date not null,
  app_version text not null check (app_version ~ '^\d{1,3}\.\d{1,3}(\.\d{1,3})?$'),
  ios_major smallint not null check (ios_major between 26 and 40),
  iphone_family text not null check (iphone_family ~ '^iPhone\d{1,2}$' or iphone_family = 'other'),
  devices_set_up text not null check (devices_set_up in ('0', '1', '2', '3-5', '6+')),
  days_until_expiry text not null check (days_until_expiry in ('0-1', '2-3', '4-7', 'gt7', 'unknown'))
);

create index sessions_received on public.sessions (received);
create index days_received on public.days (received);
create index sessions_day on public.sessions (day);
create index days_day on public.days (day);

alter table public.sessions enable row level security;
alter table public.days enable row level security;
-- Everything back, whatever the project grants on a new table, then what ingest_stats needs: to
-- read (for the day's cap) and add.
revoke all on table public.sessions, public.days from public, anon, authenticated, service_role;
grant select, insert on table public.sessions, public.days to service_role;

-- As before, and two more kinds of row, each with its own bytes a day: 256 KB of sessions and 128 KB
-- of day rows, counted as each row's own size plus 80 bytes beside it, more than the older tables'
-- 64 for their wider key. Kept 180 days, all four tables count to about 205 MB at most. A budget is
-- checked before each row, so a day can pass it by one row.
create or replace function public.ingest_stats(batch jsonb, token_sha256 text default null)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  r jsonb;
  inserted int := 0;
  refused int := 0;
  capped int := 0;
  diagnostics_budget constant bigint := 1024 * 1024;
  exits_budget constant bigint := 256 * 1024;
  sessions_budget constant bigint := 256 * 1024;
  days_budget constant bigint := 128 * 1024;
  row_overhead constant int := 64;
  uuid_row_overhead constant int := 80;
  diagnostics_bytes bigint;
  exits_bytes bigint;
  sessions_bytes bigint;
  days_bytes bigint;
  size int;
  stack jsonb;
  token bytea;
begin
  if jsonb_typeof(batch) <> 'array' or jsonb_array_length(batch) > 50 then
    raise exception 'a batch is an array of at most 50 rows';
  end if;
  -- Held until this call's transaction ends: the sums below stay true while it inserts.
  perform pg_advisory_xact_lock(hashtext('public.ingest_stats'));
  if token_sha256 is not null then
    if token_sha256 !~ '^[0-9a-f]{64}$' then
      raise exception 'a token is its SHA-256 in hex';
    end if;
    token := decode(token_sha256, 'hex');
    -- Its batch already went in: this is it again, sent after the answer was lost.
    if exists (select from public.ingest_tokens t where t.token_hash = token) then
      return jsonb_build_object('inserted', 0, 'refused', 0, 'capped', 0, 'repeated', jsonb_array_length(batch));
    end if;
  end if;
  select coalesce(sum(pg_column_size(d.*) + row_overhead), 0) into diagnostics_bytes
    from public.diagnostics d where d.received = current_date;
  select coalesce(sum(pg_column_size(e.*) + row_overhead), 0) into exits_bytes
    from public.daily_exits e where e.received = current_date;
  select coalesce(sum(pg_column_size(s.*) + uuid_row_overhead), 0) into sessions_bytes
    from public.sessions s where s.received = current_date;
  select coalesce(sum(pg_column_size(y.*) + uuid_row_overhead), 0) into days_bytes
    from public.days y where y.received = current_date;
  for r in select value from jsonb_array_elements(batch) loop
    if (r ->> 'type' = 'diagnostic' and diagnostics_bytes >= diagnostics_budget)
       or (r ->> 'type' = 'daily_exits' and exits_bytes >= exits_budget)
       or (r ->> 'type' = 'session' and sessions_bytes >= sessions_budget)
       or (r ->> 'type' = 'day' and days_bytes >= days_budget) then
      capped := capped + 1;
      continue;
    end if;
    begin
      if (r ->> 'day')::date not between current_date - 15 and current_date + 1 then
        raise check_violation;
      end if;
      if r ->> 'type' = 'diagnostic' then
        -- A stack over the table's 64 KB is left off, not the report with it.
        stack := nullif(r -> 'call_stack', 'null'::jsonb);
        if pg_column_size(stack) >= 65536 then
          stack := null;
        end if;
        insert into public.diagnostics as d (day, app_version, ios_major, iphone_family, kind, exception_type, exception_code, signal, hang_length, call_stack)
        values ((r ->> 'day')::date, r ->> 'app_version', (r ->> 'ios_major')::smallint, r ->> 'iphone_family', r ->> 'kind',
                (r ->> 'exception_type')::int, (r ->> 'exception_code')::bigint, (r ->> 'signal')::int, r ->> 'hang_length',
                stack)
        returning pg_column_size(d.*) into size;
        diagnostics_bytes := diagnostics_bytes + size + row_overhead;
      elsif r ->> 'type' = 'daily_exits' then
        insert into public.daily_exits as e (day, app_version, ios_major, iphone_family, background, foreground)
        values ((r ->> 'day')::date, r ->> 'app_version', (r ->> 'ios_major')::smallint, r ->> 'iphone_family', r -> 'background', r -> 'foreground')
        returning pg_column_size(e.*) into size;
        exits_bytes := exits_bytes + size + row_overhead;
      elsif r ->> 'type' = 'session' then
        insert into public.sessions as s (day, app_version, ios_major, iphone_family, length, end_reason, devices_peak,
          drops, drops_in_call, drops_in_background, audio_interruptions, keepalive_failed, server_restarts,
          handshakes_rejected, tcp_failed_share, udp_send_failed, proxy_used, ipv6_only, vpn_rule, dns, data)
        values ((r ->> 'day')::date, r ->> 'app_version', (r ->> 'ios_major')::smallint, r ->> 'iphone_family', r ->> 'length',
                r ->> 'end_reason', r ->> 'devices_peak', (r ->> 'drops')::smallint, (r ->> 'drops_in_call')::smallint,
                (r ->> 'drops_in_background')::smallint, (r ->> 'audio_interruptions')::smallint,
                (r ->> 'keepalive_failed')::boolean, (r ->> 'server_restarts')::smallint,
                (r ->> 'handshakes_rejected')::boolean, r ->> 'tcp_failed_share', (r ->> 'udp_send_failed')::boolean,
                (r ->> 'proxy_used')::boolean, (r ->> 'ipv6_only')::boolean, (r ->> 'vpn_rule')::boolean, r ->> 'dns',
                r ->> 'data')
        returning pg_column_size(s.*) into size;
        sessions_bytes := sessions_bytes + size + uuid_row_overhead;
      elsif r ->> 'type' = 'day' then
        insert into public.days as y (day, app_version, ios_major, iphone_family, devices_set_up, days_until_expiry)
        values ((r ->> 'day')::date, r ->> 'app_version', (r ->> 'ios_major')::smallint, r ->> 'iphone_family',
                r ->> 'devices_set_up', r ->> 'days_until_expiry')
        returning pg_column_size(y.*) into size;
        days_bytes := days_bytes + size + uuid_row_overhead;
      else
        raise check_violation;
      end if;
      inserted := inserted + 1;
    exception when check_violation or not_null_violation or invalid_text_representation or numeric_value_out_of_range
                   or invalid_datetime_format or datetime_field_overflow then
      refused := refused + 1;
    end;
  end loop;
  -- Only once a row went in: a batch that left nothing is taken as new when it comes again, and
  -- tokens can't outnumber the rows the day's caps let in.
  if token is not null and inserted > 0 then
    insert into public.ingest_tokens (token_hash) values (token);
  end if;
  return jsonb_build_object('inserted', inserted, 'refused', refused, 'capped', capped, 'repeated', 0);
end;
$$;

-- Replacing a function keeps its grants, so take back any that were added since.
revoke all on function public.ingest_stats(jsonb, text) from public, anon, authenticated, service_role;
grant execute on function public.ingest_stats(jsonb, text) to service_role;

-- Sessions and day rows are kept 180 days, as the exit counts are.
select cron.schedule('stats-sessions-retention', '21 3 * * *', $job$
  delete from public.sessions where day < current_date - 180;
  delete from public.days where day < current_date - 180;
$job$);

create view analysis.sessions_by_week with (security_invoker = true) as
select date_trunc('week', day)::date as week, app_version, end_reason,
       count(*) as sessions,
       sum(drops) as drops,
       sum(drops_in_call) as drops_in_call,
       sum(drops_in_background) as drops_in_background,
       sum(audio_interruptions) as audio_interruptions,
       sum(server_restarts) as server_restarts,
       count(*) filter (where keepalive_failed) as keepalive_failed,
       count(*) filter (where handshakes_rejected) as handshakes_rejected,
       count(*) filter (where udp_send_failed) as udp_send_failed
from public.sessions
group by 1, 2, 3
having count(*) >= 5;

create view analysis.days_by_week with (security_invoker = true) as
select date_trunc('week', day)::date as week, app_version, count(*) as days
from public.days
group by 1, 2
having count(*) >= 5;

revoke all on table analysis.sessions_by_week, analysis.days_by_week from public, anon, authenticated, service_role;
