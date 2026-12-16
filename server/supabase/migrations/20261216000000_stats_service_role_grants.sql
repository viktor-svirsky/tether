-- The ingest function's role reads (for the day's cap) and adds, nothing more. A project that grants
-- every new table in public to the API's roles, as tether-stats does, had given it the rest as well.
revoke all on table public.diagnostics, public.daily_exits from service_role;
grant select, insert on table public.diagnostics, public.daily_exits to service_role;
