// Supabase Edge Function `ingest`: where the app's anonymous stats go. See server/README.md.

import { makeHandler } from "./handler.ts";

Deno.serve(makeHandler({
  env: {
    url: Deno.env.get("SUPABASE_URL"),
    publishableKeys: Deno.env.get("SUPABASE_PUBLISHABLE_KEYS"),
    secretKeys: Deno.env.get("SUPABASE_SECRET_KEYS"),
  },
  fetch,
  now: () => new Date(),
  log: (line) => console.log(line),
}));
