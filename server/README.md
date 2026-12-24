# Tether's stats server

Where release builds of Tether send their anonymous stats (#430, #431). It's a Supabase project on
the free plan: one Edge Function that takes the app's batches, and a Postgres database it writes to.
The app's side is in `Sources/Stats*.swift`, and Settings > What's sent shows exactly what's sent.

## What it keeps

- `diagnostics`: one row per MetricKit report (a crash, a hang, too much CPU or disk writing, a slow
  launch): the day, the app's version, the iOS major version, the iPhone's family (like `iPhone17`),
  the kind, the exception type, code and signal, how long a hang was (in four ranges), and the call
  stack with each frame's binary UUID and offset, which symbolicate against the release's dSYMs.
- `daily_exits`: each day's counts of how iOS ended Tether in the background and on screen.
- `sessions`: one row per sharing session: the day it ended, the version, iOS and iPhone family, how
  long (in five ranges) and why it ended, the most devices connected at once (in five ranges),
  dropped connections (also how many during a call and in the background), sound interruptions and
  server restarts (counts up to 50), whether the sound, a handshake or a UDP send failed, the share
  of TCP connections that failed (in four ranges), whether the proxy and Only share through a VPN
  were in use, whether the carrier was IPv6 only, which DNS choice (never an address or a Control D
  profile), and the data used (in four ranges).
- `days`: at most about one row a day from each iPhone Tether runs on: the day, the version, iOS and
  iPhone family, how many devices are set up (in five ranges) and how many days until the signing
  expires (in four ranges, or `unknown`).
- `ingest_tokens`: the SHA-256 of each batch's token and the day it came, so a batch sent again after
  its answer was lost goes in once (#446). Beside no report, and kept 17 days.

Nothing else. No address is read or kept (the function reads no header but `apikey`, `Content-Type`,
`Content-Length` and `Idempotency-Key`), no time finer than the day, and no ID of the iPhone or of the install: a
batch's token is random, made for that batch alone, and the same only on its retries, and the `id`
of a session or day row is random, made by the database for that row alone. Diagnostic reports
(crashes, hangs, slow launches and the like) are deleted 90 days after their day, the daily exit
counts, sessions and day rows after 180 and the tokens after 17, by nightly `pg_cron` jobs.

The publishable key can't read the tables through the API: row-level security is on with no policy, and only
`public.ingest_stats`, which only the secret key may call, writes to them. The secret key bypasses row-level security and could add rows past the function and
its budgets, and could read the tables, so it stays on the server. The views in the
`analysis` schema, read from the dashboard or SQL, leave out any group under 5 rows.

## Reading sessions and day rows

- `end_reason`:
  - `hotspot_off`: the hotspot was gone for 3 minutes. Back sooner is the same session, since the
    hotspot's network goes when its last device leaves.
  - `idle`, `low_battery`, `unplugged`, `by_you`: Tether's own rules or you stopped it.
  - `ios_ended`: the session was still open at the next launch. That's iOS killing Tether, and also
    swiping it away, restarting the iPhone or a crash: they can't be told apart. Crashes come apart
    from this, as `diagnostics`.
  - `unknown`: the server failed, or the session was still open after an update of Tether or iOS.
  - `crash`: accepted, but the app doesn't send it.
- `length` is by the iPhone's clock, so a clock change during a session skews it.
- `drops` are connected devices that went quiet for 3 minutes, as the disconnect notice decides: a
  laptop closed on purpose counts too, and so do devices that leave with the hotspot.
  `drops_in_call` and `drops_in_background` say how things were at the first check that found the
  device gone, which can be minutes after it went.
- `keepalive_failed` means the sound that keeps Tether running couldn't be played again.
  `handshakes_rejected` means the server counted any rejected packet. `proxy_used` means traffic
  through the proxy was seen, not only that it was on.
- `ipv6_only` is read from the cellular interface `pdp_ip0` alone, so it can miss.
- `days_until_expiry` goes by the profile the copy was signed with, which a SideStore or AltStore
  refresh doesn't change. It's `unknown` when that isn't known or is past.
- Day rows per day are only roughly the iPhones running Tether that day. The app keeps to one a day
  as well as it can, nothing on the server can check it, and anyone with the publishable key can add
  rows.

With few people using Tether, a mix such as version, iPhone family, DNS choice, VPN rule and device
count can point at one of them, and a group of 5 rows isn't 5 people. Random ids keep no order, but
rows of one batch still arrive on the same day, the database's own system columns and Supabase's
request logs can tie them together. So the views group only by week, version and end reason: keep the
rows private, and share only totals over at least a week.

## How a batch goes in

1. The app sends `POST /functions/v1/ingest` with `{"rows": [...]}`, at most 50 rows and 512 KB, and
   the project's publishable key in the `apikey` header (never as a Bearer token), and the batch's
   token in `Idempotency-Key`: 16 random bytes in lowercase hex, the same on every retry of the batch,
   which carries the batch's rows that are still waiting and no other. 1.15.2 sends none.
2. The function (`supabase/functions/ingest`) checks the key against `SUPABASE_PUBLISHABLE_KEYS`, then
   every row against the same rules as the app (`validate.ts`). A row that doesn't fit is refused on
   its own and the rest go in.
3. It calls `public.ingest_stats` with the secret key from `SUPABASE_SECRET_KEYS`, and the token's
   SHA-256, never the token. A batch whose token is kept already inserts nothing and counts as
   repeated; a batch of which a row went in keeps its token. The database checks
   each row again and takes, a day, at most 1 MB of diagnostic reports, 256 KB of exits, 256 KB of
   sessions (about 1,200) and 128 KB of day rows (about 800), one batch at a time. It counts each
   row's size plus what Postgres keeps beside it: 64 bytes, or 80 for sessions and day rows. Each
   budget is checked before a row goes in, so a day can pass it by that one row, and it goes by the
   day a row came, not the day it's about. A row over the cap isn't kept: the app deletes it all the
   same. With diagnostic reports kept 90 days and the rest 180, that counts to about 205 MB, which
   stays under a free project's 500 MB even at twice that on disk, so the public key can't push the
   project past it. A token is kept only for a batch of which a row went in, so there are no more of
   them a day than rows, about 35 MB at most over their 17 days. A flood can still crowd out one
   day's real reports. On a paid plan the budgets at the top of `ingest_stats` can go up.
4. It answers `200` with how many went in, were refused, were over the cap and were in already. The app deletes the
   batch on any 2xx, drops it on a 4xx other than 429, and tries again later on a 429, 5xx or no answer.

## Set it up

This repository doesn't create the project. To set one up:

1. Make a Supabase project (the free plan is enough) and link it: `supabase link --project-ref <ref>`.
2. `supabase db push` applies `supabase/migrations`. The migration turns on `pg_cron` for the cleanup.
   On a project already running, push the database before the function: the function a migration
   comes with can call what only that migration makes, while the old function still works with the
   new database.
3. `supabase functions deploy ingest`. `config.toml` turns off the gateway's JWT check, since the
   new publishable keys aren't JWTs; the function checks the key itself.
4. In the repository's Actions secrets, set `TETHER_STATS_URL` to
   `https://<ref>.supabase.co/functions/v1/ingest` and `TETHER_STATS_KEY` to the publishable key. The
   release workflow builds them into `Info.plist`. Without them a build has nowhere to send, and
   `scripts/build-ipa.sh` says so.

The publishable key is in every release, so it isn't a secret: what keeps the database safe is that
it can only call the function, the function only takes rows that fit, and the database caps each day.

A free project pauses after a week with no requests and logs are kept for a day.

## Deploying to production

The order is database, function, check, app. An older function or database answers a batch with
`200` and counts its session and day rows as refused, so the app deletes them: both have to be new
before the app that sends them is released. The released apps work with either.

Run these from `server/`. **Never run `supabase/tests` against the project's database: they delete
and truncate its tables.**

1. Check which project is linked: `supabase projects list` marks it. It has to be the stats project.
2. `supabase migration list --linked`: every earlier migration is on both sides, and only the new
   one is local alone. If anything else differs, stop and find out why.
3. `supabase db push --linked --dry-run` names the new migration and no other.
4. `supabase db push --linked`. In the SQL editor, `select jobname, schedule, active from cron.job`
   shows the retention jobs, the new one among them.
5. `supabase functions deploy ingest`
6. Send a batch with a row of each kind, under a version no release or test has, `999.999.999`, dated
   today. First check that no table holds it: each `select count(*) from public.<table> where
   app_version = '999.999.999'` answers 0.

   ```sh
   body=$(jq -c --arg day "$(date -u +%F)" '
     def zeros($keys): $keys | split(" ") | map({(.): 0}) | add;
     {day: $day, app_version: "999.999.999", ios_major: 26, iphone_family: "iPhone17"} as $source
     | .rows |= map(. + $source)
     | .rows += [
         $source + {type: "diagnostic", kind: "launch"},
         $source + {type: "daily_exits",
           background: zeros("normal abnormal watchdog cpu_limit memory_limit memory_pressure suspended_with_locked_file bad_access illegal_instruction task_assertion_timeout"),
           foreground: zeros("normal abnormal watchdog memory_limit bad_access illegal_instruction")}
       ]' supabase/functions/ingest/testdata/rows.json)
   token=$(openssl rand -hex 16)
   curl -sS "https://<ref>.supabase.co/functions/v1/ingest" -H "apikey: <publishable key>" \
     -H "Content-Type: application/json" -H "Idempotency-Key: $token" --data-binary "$body"
   ```

   It answers `{"inserted":4,"refused":0,"capped":0,"repeated":0}`, and the same `curl` again
   `"inserted":0` and `"repeated":4`. Then delete the rows in the SQL editor:

   ```sql
   delete from public.diagnostics where app_version = '999.999.999';
   delete from public.daily_exits where app_version = '999.999.999';
   delete from public.sessions where app_version = '999.999.999';
   delete from public.days where app_version = '999.999.999';
   ```

7. Release the app. The next day, `select * from cron.job_run_details order by start_time desc limit 5`
   shows the jobs running and succeeding.

To go back before the app is released, deploy the function from the commit before: the new tables
stay, unused. Once the app is out, don't roll back the function or `ingest_stats`, or the new rows
are lost. Fix forward, and if batches must stop going in meanwhile, have the function answer `503`:
the app keeps its rows and tries again, for up to 14 days.

## Tests

```sh
cd supabase/functions/ingest
deno test
```

CI runs them with `deno fmt --check`, `deno lint` and `deno check`.

The migrations and `ingest_stats` are tested against an empty plain Postgres 16 (CI starts one;
anything before 15 can't make the views):

```sh
cd supabase
PGHOST=localhost PGUSER=postgres PGDATABASE=postgres sh tests/run.sh
```
