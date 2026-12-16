-- A batch sent again after its answer was lost goes in once (#446). The app sends a random token
-- with each batch, the same on every retry of it, and the ingest function passes on its SHA-256. The
-- hash is kept in a table of its own, beside no row and with nothing but the day it came, so the
-- reports still carry no ID. A batch whose token is there already inserts nothing. A batch without
-- one, as 1.15.2 sends, goes in as before.

create table public.ingest_tokens (
  token_hash bytea primary key check (octet_length(token_hash) = 32),
  received date not null default current_date
);

alter table public.ingest_tokens enable row level security;
revoke all on table public.ingest_tokens from anon, authenticated, service_role;
grant select, insert on table public.ingest_tokens to service_role;

-- Replaced, not overloaded: with both, a call without a token would match either.
drop function public.ingest_stats(jsonb);

-- As before, and: with a token already kept it inserts nothing and counts the batch as repeated,
-- also once the day is full. Checked under the same lock as the caps, so two copies of a batch at
-- once can't both go in.
create function public.ingest_stats(batch jsonb, token_sha256 text default null)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  r jsonb;
  inserted int := 0;
  refused int := 0;
  capped int := 0;
  diagnostics_budget constant bigint := 1024 * 1024;
  exits_budget constant bigint := 256 * 1024;
  row_overhead constant int := 64;
  diagnostics_bytes bigint;
  exits_bytes bigint;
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
  for r in select value from jsonb_array_elements(batch) loop
    if (r ->> 'type' = 'diagnostic' and diagnostics_bytes >= diagnostics_budget)
       or (r ->> 'type' = 'daily_exits' and exits_bytes >= exits_budget) then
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

revoke all on function public.ingest_stats(jsonb, text) from public, anon, authenticated;
grant execute on function public.ingest_stats(jsonb, text) to service_role;

-- A token outlives what its batch could still put in: a row's day may be 15 days behind the server's,
-- so after that its retry is refused anyway. 17, to leave room.
select cron.schedule('stats-token-retention', '19 3 * * *', $job$
  delete from public.ingest_tokens where received < current_date - 17;
$job$);
