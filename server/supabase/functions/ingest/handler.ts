// The ingest function's request handling, apart from Deno.serve so the tests can call it.
//
// It takes one POST of `{"rows": [...]}` with the publishable key in `apikey`, checks every row,
// and hands the ones that fit to `public.ingest_stats` with the secret key. The batch's random token,
// in `Idempotency-Key`, goes on only as its SHA-256, so a batch sent again goes in once (#446). It
// reads no address header, and logs only counts.

import { keysIn, maxBodyBytes, validateBatch } from "./validate.ts";

export type Env = {
  url: string | undefined;
  publishableKeys: string | undefined;
  secretKeys: string | undefined;
};

export type Deps = {
  env: Env;
  fetch: typeof fetch;
  now: () => Date;
  log: (line: string) => void;
};

/// A batch's token: 16 random bytes in lowercase hex, the same on every retry of it.
const tokenPattern = /^[0-9a-f]{32}$/;

async function sha256(text: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function reply(status: number, body?: Record<string, unknown>): Response {
  return new Response(body ? JSON.stringify(body) : null, {
    status,
    headers: body ? { "Content-Type": "application/json" } : {},
  });
}

/// The body, or nil when it's longer than `maxBodyBytes`, whatever Content-Length says.
async function readBody(request: Request): Promise<Uint8Array | null> {
  const declared = Number(request.headers.get("content-length") ?? "0");
  if (declared > maxBodyBytes) return null;
  if (!request.body) return new Uint8Array();
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let length = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    length += value.length;
    if (length > maxBodyBytes) {
      await reader.cancel();
      return null;
    }
    chunks.push(value);
  }
  const body = new Uint8Array(length);
  let offset = 0;
  for (const chunk of chunks) {
    body.set(chunk, offset);
    offset += chunk.length;
  }
  return body;
}

export function makeHandler(deps: Deps): (request: Request) => Promise<Response> {
  return async (request) => {
    if (request.method !== "POST") return reply(405);
    const publishable = keysIn(deps.env.publishableKeys);
    const secret = keysIn(deps.env.secretKeys)[0];
    if (!deps.env.url || publishable.length === 0 || !secret) {
      deps.log("ingest: not set up");
      return reply(503);
    }
    const key = request.headers.get("apikey");
    if (!key || !publishable.includes(key)) return reply(401);
    if (!(request.headers.get("content-type") ?? "").toLowerCase().startsWith("application/json")) return reply(415);
    const token = request.headers.get("idempotency-key");
    if (token !== null && !tokenPattern.test(token)) return reply(400);

    const body = await readBody(request);
    if (body === null) return reply(413);
    let json: unknown;
    try {
      json = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(body));
    } catch {
      return reply(400);
    }
    const checked = validateBatch(json, deps.now());
    if (checked === null) return reply(400);
    if (checked.rows.length === 0) {
      deps.log(`ingest: 0 in, ${checked.refused} refused here`);
      return reply(200, { inserted: 0, refused: checked.refused, capped: 0, repeated: 0 });
    }

    let response: Response;
    try {
      response = await deps.fetch(`${deps.env.url}/rest/v1/rpc/ingest_stats`, {
        method: "POST",
        headers: { "apikey": secret, "Content-Type": "application/json" },
        body: JSON.stringify(token === null ? { batch: checked.rows } : { batch: checked.rows, token_sha256: await sha256(token) }),
      });
    } catch {
      deps.log("ingest: the database couldn't be reached");
      return reply(503);
    }
    if (!response.ok) {
      deps.log(`ingest: the database answered ${response.status}`);
      await response.body?.cancel();
      return reply(503);
    }
    // The app deletes a batch on any 2xx, so one goes back only when the database's counts account
    // for every row it was given. Anything else is a try-again.
    const result = await response.json().catch(() => null) as Record<string, unknown> | null;
    const count = (value: unknown) => Number.isSafeInteger(value) && (value as number) >= 0 ? value as number : null;
    const inserted = count(result?.inserted);
    const refusedThere = count(result?.refused);
    const capped = count(result?.capped);
    // A batch the database already has, from its token: every row of it counts here.
    const repeated = count(result?.repeated ?? 0);
    if (
      inserted === null || refusedThere === null || capped === null || repeated === null ||
      inserted + refusedThere + capped + repeated !== checked.rows.length
    ) {
      deps.log("ingest: the database's answer didn't account for the batch");
      return reply(503);
    }
    const refused = checked.refused + refusedThere;
    deps.log(`ingest: ${inserted} in, ${refused} refused, ${capped} over the day's cap, ${repeated} already in`);
    return reply(200, { inserted, refused, capped, repeated });
  };
}
