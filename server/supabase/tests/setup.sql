-- What a Supabase project already has and a plain Postgres doesn't, for the tests: the API's roles
-- and a stand-in for pg_cron's schedule.
do $$
declare
  name text;
begin
  foreach name in array array['anon', 'authenticated', 'service_role'] loop
    if not exists (select from pg_roles where rolname = name) then
      execute format('create role %I', name);
    end if;
  end loop;
end $$;
create schema cron;
-- Like pg_cron's own table, so the tests can run what was scheduled.
create table cron.job (jobid bigint generated always as identity primary key, jobname text unique, schedule text, command text);
create function cron.schedule(name text, expr text, cmd text) returns bigint language sql as $$
  insert into cron.job (jobname, schedule, command) values (name, expr, cmd) returning jobid
$$;
