import assert from "node:assert/strict";
import { type Deps, makeHandler } from "./handler.ts";
import { backgroundKeys, foregroundKeys } from "./validate.ts";
import fixture from "./testdata/rows.json" with { type: "json" };

const env = {
  url: "https://example.supabase.co",
  publishableKeys: '{"default":"sb_publishable_test"}',
  secretKeys: '{"default":"sb_secret_test"}',
};

const row = { type: "diagnostic", day: "2026-10-17", app_version: "1.15", ios_major: 26, iphone_family: "iPhone17", kind: "launch" };

function setup(answer: () => Response = () => Response.json({ inserted: 1, refused: 0, capped: 0 }), now = "2026-10-17T12:00:00Z") {
  const calls: { url: string; init: RequestInit }[] = [];
  const lines: string[] = [];
  const deps: Deps = {
    env,
    fetch: ((url: string, init: RequestInit) => {
      calls.push({ url, init });
      return Promise.resolve(answer());
    }) as typeof fetch,
    now: () => new Date(now),
    log: (line) => lines.push(line),
  };
  return { handle: makeHandler(deps), calls, lines };
}

function post(body: unknown, headers: Record<string, string> = {}): Request {
  return new Request("https://example.supabase.co/functions/v1/ingest", {
    method: "POST",
    headers: { "apikey": "sb_publishable_test", "Content-Type": "application/json", "X-Forwarded-For": "203.0.113.9", ...headers },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
}

Deno.test("a batch goes to the database with the secret key, and nothing about the sender", async () => {
  const { handle, calls, lines } = setup();
  const response = await handle(post({ rows: [row, { type: "nope" }] }));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { inserted: 1, refused: 1, capped: 0, repeated: 0 });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, "https://example.supabase.co/rest/v1/rpc/ingest_stats");
  const headers = calls[0].init.headers as Record<string, string>;
  assert.equal(headers.apikey, "sb_secret_test");
  assert.equal(headers.Authorization, undefined);
  const sent = String(calls[0].init.body);
  assert.ok(!sent.includes("203.0.113.9"));
  assert.equal(JSON.parse(sent).batch.length, 1);
  assert.ok(lines.every((line) => !line.includes("203.0.113.9")));
});

Deno.test("the publishable key is checked", async () => {
  const { handle, calls } = setup();
  assert.equal((await handle(post({ rows: [row] }, { apikey: "sb_publishable_other" }))).status, 401);
  assert.equal((await handle(post({ rows: [row] }, { apikey: "" }))).status, 401);
  assert.equal((await handle(post({ rows: [row] }, { apikey: "sb_secret_test" }))).status, 401);
  assert.equal(calls.length, 0);
});

Deno.test("what isn't a batch is refused before the database", async () => {
  const { handle, calls } = setup();
  assert.equal((await handle(new Request("https://x/ingest", { method: "GET" }))).status, 405);
  assert.equal((await handle(post("{", {}))).status, 400);
  assert.equal((await handle(post({ rows: [row] }, { "Content-Type": "text/plain" }))).status, 415);
  assert.equal((await handle(post({ rows: "x".repeat(600 * 1024) }))).status, 413);
  assert.equal((await handle(post({ rows: Array(51).fill(row) }))).status, 400);
  assert.equal(calls.length, 0);
});

Deno.test("a batch where nothing fits doesn't reach the database", async () => {
  const { handle, calls } = setup();
  const response = await handle(post({ rows: [{ ...row, ios_major: 3 }] }));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { inserted: 0, refused: 1, capped: 0, repeated: 0 });
  assert.equal(calls.length, 0);
});

Deno.test("when the database fails, the app is told to try later", async () => {
  const { handle } = setup(() => new Response("no", { status: 500 }));
  assert.equal((await handle(post({ rows: [row] }))).status, 503);
});

Deno.test("without its keys, the function says it isn't set up", async () => {
  const lines: string[] = [];
  const handle = makeHandler({ env: { ...env, secretKeys: undefined }, fetch, now: () => new Date(), log: (line) => lines.push(line) });
  assert.equal((await handle(post({ rows: [row] }))).status, 503);
  assert.deepEqual(lines, ["ingest: not set up"]);
});

Deno.test("when the database can't be reached, the app is told to try later", async () => {
  const lines: string[] = [];
  const handle = makeHandler({
    env,
    fetch: (() => Promise.reject(new TypeError("connection refused"))) as typeof fetch,
    now: () => new Date("2026-10-17T12:00:00Z"),
    log: (line) => lines.push(line),
  });
  assert.equal((await handle(post({ rows: [row] }))).status, 503);
  assert.deepEqual(lines, ["ingest: the database couldn't be reached"]);
});

Deno.test("an answer from the database that doesn't account for every row is a try-again", async () => {
  const answers = [
    () => new Response("<html>", { status: 200 }),
    () => Response.json({}),
    () => Response.json({ inserted: 1, refused: 0 }),
    () => Response.json({ inserted: "1", refused: 0, capped: 0 }),
    () => Response.json({ inserted: 1, refused: 0, capped: 0 }),
    () => Response.json({ inserted: 3, refused: -1, capped: 0 }),
    () => Response.json({ inserted: 1.5, refused: 0.5, capped: 0 }),
    () => Response.json({ inserted: 0, refused: 0, capped: 0, repeated: 1 }),
    () => Response.json({ inserted: 0, refused: 0, capped: 0, repeated: "2" }),
  ];
  for (const answer of answers) {
    const { handle, lines } = setup(answer);
    // Two rows that fit go to the database, so a count of one leaves one unaccounted for.
    const response = await handle(post({ rows: [row, row, { type: "nope" }] }));
    assert.equal(response.status, 503);
    assert.deepEqual(lines, ["ingest: the database's answer didn't account for the batch"]);
  }
  const { handle } = setup(() => Response.json({ inserted: 1, refused: 0, capped: 1 }));
  const response = await handle(post({ rows: [row, row, { type: "nope" }] }));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { inserted: 1, refused: 1, capped: 1, repeated: 0 });
});

Deno.test("a body over the limit is refused whether or not its length is given", async () => {
  const { handle, calls } = setup();
  // A stream has no Content-Length, so the limit is counted as it's read.
  const chunk = new Uint8Array(64 * 1024).fill(0x20);
  let pulled = 0;
  const stream = new ReadableStream<Uint8Array>({
    pull(controller) {
      pulled++;
      if (pulled > 100) controller.close();
      else controller.enqueue(chunk);
    },
  });
  const streamed = new Request("https://example.supabase.co/functions/v1/ingest", {
    method: "POST",
    headers: { "apikey": "sb_publishable_test", "Content-Type": "application/json" },
    body: stream,
  });
  assert.equal(streamed.headers.get("content-length"), null);
  assert.equal((await handle(streamed)).status, 413);
  assert.ok(pulled < 100, "it stops reading once past the limit");
  // A length that says too much is refused before reading.
  const claimed = post({ rows: [row] }, { "Content-Length": String(600 * 1024) });
  assert.equal(claimed.headers.get("content-length"), String(600 * 1024));
  assert.equal((await handle(claimed)).status, 413);
  assert.equal(calls.length, 0);
});

Deno.test("a body that isn't UTF-8, or is empty, is refused", async () => {
  const { handle, calls } = setup();
  const notUTF8 = new Request("https://example.supabase.co/functions/v1/ingest", {
    method: "POST",
    headers: { "apikey": "sb_publishable_test", "Content-Type": "application/json" },
    body: new Uint8Array([0x7b, 0x22, 0xff, 0xfe, 0x22, 0x7d]),
  });
  assert.equal((await handle(notUTF8)).status, 400);
  assert.equal((await handle(post(""))).status, 400);
  assert.equal(calls.length, 0);
});

Deno.test("JSON with a charset is taken", async () => {
  const { handle, calls } = setup();
  const response = await handle(post({ rows: [row] }, { "Content-Type": "application/json; charset=utf-8" }));
  assert.equal(response.status, 200);
  assert.equal(calls.length, 1);
});

const token = "0123456789abcdef0123456789abcdef";
const tokenSHA256 = "3eb1bd439947eb762998e566ccc2e099c791118b2f40579cc4f7da2b5061b7f9";

Deno.test("a batch's token goes to the database as its SHA-256 only (#446)", async () => {
  const { handle, calls, lines } = setup();
  const response = await handle(post({ rows: [row] }, { "Idempotency-Key": token }));
  assert.equal(response.status, 200);
  const sent = String(calls[0].init.body);
  const body = JSON.parse(sent);
  assert.deepEqual(Object.keys(body).sort(), ["batch", "token_sha256"]);
  assert.equal(body.batch.length, 1);
  assert.equal(body.token_sha256, tokenSHA256);
  assert.ok(!sent.includes(token));
  assert.ok(lines.every((line) => !line.includes(token) && !line.includes(tokenSHA256)));
});

Deno.test("without a token, as 1.15.2 sends, the database gets the batch alone", async () => {
  const { handle, calls } = setup();
  assert.equal((await handle(post({ rows: [row] }))).status, 200);
  assert.deepEqual(Object.keys(JSON.parse(String(calls[0].init.body))), ["batch"]);
});

Deno.test("a token that isn't 32 lowercase hex digits is refused before the database", async () => {
  const { handle, calls } = setup();
  for (const bad of ["", "x", token.toUpperCase(), token + "0", token.slice(1), "g".repeat(32)]) {
    assert.equal((await handle(post({ rows: [row] }, { "Idempotency-Key": bad }))).status, 400, bad);
  }
  assert.equal(calls.length, 0);
});

Deno.test("a batch the database already has is answered as taken, so the app deletes it", async () => {
  const { handle, lines } = setup(() => Response.json({ inserted: 0, refused: 0, capped: 0, repeated: 2 }));
  const response = await handle(post({ rows: [row, row, { type: "nope" }] }, { "Idempotency-Key": token }));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { inserted: 0, refused: 1, capped: 0, repeated: 2 });
  assert.deepEqual(lines, ["ingest: 0 in, 1 refused, 0 over the day's cap, 2 already in"]);
});

Deno.test("a batch of all four kinds goes to the database as it came", async () => {
  const { handle, calls } = setup(() => Response.json({ inserted: 4, refused: 0, capped: 0, repeated: 0 }), "2026-12-24T12:00:00Z");
  const source = { day: "2026-12-20", app_version: "1.17.0", ios_major: 26, iphone_family: "iPhone17" };
  const exits = {
    type: "daily_exits",
    ...source,
    background: Object.fromEntries(backgroundKeys.map((key) => [key, 0])),
    foreground: Object.fromEntries(foregroundKeys.map((key) => [key, 0])),
  };
  const crash = { type: "diagnostic", ...source, kind: "launch" };
  const response = await handle(post({ rows: [...fixture.rows, exits, crash, { ...fixture.rows[0], device: "x" }] }));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { inserted: 4, refused: 1, capped: 0, repeated: 0 });
  const sent = JSON.parse(String(calls[0].init.body)).batch;
  assert.deepEqual(sent.slice(0, 3), [...fixture.rows, exits]);
  assert.equal(sent.length, 4);
});
