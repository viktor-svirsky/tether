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

Nothing else. No address is read or kept (the function reads no header but `apikey` and
`Content-Type`), no time finer than the day, and no ID of the iPhone or of the install. Diagnostic
reports (crashes, hangs, slow launches and the like) are deleted after 90 days and the daily counts after 180, by a nightly `pg_cron` job.

Nobody reads the tables through the API: row-level security is on with no policy, and only
`public.ingest_stats`, which only the secret key may call, writes to them. The views in the
`analysis` schema, read from the dashboard or SQL, leave out any group under 5 rows.

## How a batch goes in

1. The app sends `POST /functions/v1/ingest` with `{"rows": [...]}`, at most 50 rows and 512 KB, and
   the project's publishable key in the `apikey` header (never as a Bearer token).
2. The function (`supabase/functions/ingest`) checks the key against `SUPABASE_PUBLISHABLE_KEYS`, then
   every row against the same rules as the app (`validate.ts`). A row that doesn't fit is refused on
   its own and the rest go in.
3. It calls `public.ingest_stats` with the secret key from `SUPABASE_SECRET_KEYS`. The database checks
   each row again and takes at most 1 MB of diagnostic reports and 256 KB of exits a day, counting
   64 bytes a row for what Postgres keeps beside it, one batch at a time. With diagnostic reports kept
   90 days and exits 180, that counts to about 135 MB, and stays well under a free project's 500 MB
   even at twice that on disk, so the public key can't push the project past it. A flood can still
   crowd out one day's real reports. On a paid plan the two budgets at the top of `ingest_stats` can go up.
4. It answers `200` with how many went in, were refused and were over the cap. The app deletes the
   batch on any 2xx, drops it on a 4xx other than 429, and tries again later on a 429, 5xx or no answer.

## Set it up

This repository doesn't create the project. To set one up:

1. Make a Supabase project (the free plan is enough) and link it: `supabase link --project-ref <ref>`.
2. `supabase db push` applies `supabase/migrations`. The migration turns on `pg_cron` for the cleanup.
3. `supabase functions deploy ingest`. `config.toml` turns off the gateway's JWT check, since the
   new publishable keys aren't JWTs; the function checks the key itself.
4. In the repository's Actions secrets, set `TETHER_STATS_URL` to
   `https://<ref>.supabase.co/functions/v1/ingest` and `TETHER_STATS_KEY` to the publishable key. The
   release workflow builds them into `Info.plist`. Without them a build has nowhere to send, and
   `scripts/build-ipa.sh` says so.

The publishable key is in every release, so it isn't a secret: what keeps the database safe is that
it can only call the function, the function only takes rows that fit, and the database caps each day.

A free project pauses after a week with no requests and logs are kept for a day.

## Tests

```sh
cd supabase/functions/ingest
deno test
```

CI runs them with `deno fmt --check`, `deno lint` and `deno check`.

The migration and `ingest_stats` are tested against a plain Postgres 16 (CI starts one):

```sh
cd supabase
PGHOST=localhost PGUSER=postgres PGDATABASE=postgres sh tests/run.sh
```
