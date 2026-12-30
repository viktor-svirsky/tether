import assert from "node:assert/strict";
import {
  backgroundKeys,
  foregroundKeys,
  type Frame,
  frameBudget,
  keysIn,
  maxDepth,
  maxRows,
  maxStackBytes,
  validateBatch,
  validateRow,
} from "./validate.ts";
import fixture from "./testdata/rows.json" with { type: "json" };

const today = new Date("2026-10-17T12:00:00Z");

function crash(extra: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    type: "diagnostic",
    day: "2026-10-17",
    app_version: "1.15",
    ios_major: 26,
    iphone_family: "iPhone17",
    kind: "crash",
    exception_type: 1,
    exception_code: 0,
    signal: 11,
    call_stack: {
      callStackPerThread: true,
      callStacks: [{
        threadAttributed: true,
        callStackRootFrames: [{
          binaryName: "Tether",
          binaryUUID: "6D8A1F3B-0C2E-4B7A-9E1D-2F3C4B5A6D7E",
          offsetIntoBinaryTextSegment: 123456,
          sampleCount: 1,
          subFrames: [{
            binaryName: "libswiftCore.dylib",
            binaryUUID: "11111111-2222-3333-4444-555555555555",
            offsetIntoBinaryTextSegment: 42,
            sampleCount: 1,
          }],
        }],
      }],
    },
    ...extra,
  };
}

function exits(extra: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    type: "daily_exits",
    day: "2026-10-16",
    app_version: "1.15",
    ios_major: 26,
    iphone_family: "iPhone17",
    background: Object.fromEntries(backgroundKeys.map((key) => [key, 1])),
    foreground: Object.fromEntries(foregroundKeys.map((key) => [key, 0])),
    ...extra,
  };
}

Deno.test("a row as the app sends it goes through unchanged", () => {
  assert.deepEqual(validateRow(crash(), today), { ...crash(), hang_length: null });
  assert.deepEqual(validateRow(exits(), today), exits());
  const hang = {
    type: "diagnostic",
    day: "2026-10-17",
    app_version: "1.15.2",
    ios_major: 27,
    iphone_family: "other",
    kind: "hang",
    hang_length: "3-10s",
  };
  assert.deepEqual(validateRow(hang, today), { ...hang, exception_type: null, exception_code: null, signal: null, call_stack: null });
});

Deno.test("the source fields must look like the app's", () => {
  const bad: Record<string, unknown>[] = [
    { app_version: "1.15 (42)" },
    { app_version: "10.0.0.1" },
    // LiveContainer's own versions and a repackaged Tether's, seen on the server in December 2026.
    { app_version: "3.8.0" },
    { app_version: "3.8.16" },
    { app_version: "5.6.1" },
    { app_version: "0.9" },
    { app_version: "10.0" },
    { app_version: 1.15 },
    { ios_major: 25 },
    { ios_major: 41 },
    { ios_major: 26.5 },
    { ios_major: "26" },
    { iphone_family: "iPhone17,1" },
    { iphone_family: "Vik's iPhone" },
    { iphone_family: "iPad16" },
    { day: "2026-10-01" },
    { day: "2026-10-19" },
    { day: "2026-02-30" },
    { day: "17/10/2026" },
    { kind: "panic" },
    { type: "session" },
  ];
  for (const change of bad) {
    assert.equal(validateRow(crash(change), today), null, JSON.stringify(change));
  }
  assert.notEqual(validateRow(crash({ app_version: "2.0.0" }), today), null, "the next major version is in");
  assert.notEqual(validateRow(crash({ day: "2026-10-02" }), today), null, "15 days back is still in");
  assert.notEqual(validateRow(crash({ day: "2026-10-18" }), today), null, "a day ahead is still in");
});

Deno.test("no key the app doesn't send, at any depth", () => {
  assert.equal(validateRow(crash({ ip: "10.0.0.7" }), today), null);
  assert.equal(validateRow(exits({ background: { ...exits().background as object, hostname: 1 } }), today), null);
  const stack = crash().call_stack as { callStacks: { callStackRootFrames: Frame[] }[] };
  const withAddress = structuredClone(stack);
  (withAddress.callStacks[0].callStackRootFrames[0] as Record<string, unknown>).address = 4_295_000_000;
  assert.equal(validateRow(crash({ call_stack: withAddress }), today), null);
  const withPath = structuredClone(stack);
  withPath.callStacks[0].callStackRootFrames[0].binaryName = "/private/var/containers/Tether.app/Tether";
  assert.equal(validateRow(crash({ call_stack: withPath }), today), null);
  const withHost = structuredClone(stack);
  withHost.callStacks[0].callStackRootFrames[0].binaryName = "evil.example.com";
  assert.equal(validateRow(crash({ call_stack: withHost }), today), null);
});

Deno.test("numbers stay in their ranges", () => {
  assert.equal(validateRow(crash({ exception_type: 2 ** 31 }), today), null);
  assert.equal(validateRow(crash({ signal: "11" }), today), null);
  assert.equal(validateRow(crash({ hang_length: "3-10s" }), today), null, "only a hang has a length");
  assert.equal(validateRow(exits({ foreground: { ...exits().foreground as object, abnormal: 100_001 } }), today), null);
  assert.equal(validateRow(exits({ foreground: { ...exits().foreground as object, abnormal: -1 } }), today), null);
  const missing = { ...exits().background as Record<string, number> };
  delete missing.watchdog;
  assert.equal(validateRow(exits({ background: missing }), today), null);
});

Deno.test("a 64-bit exception code that lost its digits is kept as unknown", () => {
  const row = validateRow(crash({ exception_code: 2 ** 63 }), today);
  assert.equal(row?.type === "diagnostic" ? row.exception_code : "refused", null);
});

Deno.test("a call stack over the frame budget or too deep is refused", () => {
  const wide = {
    callStackPerThread: true,
    callStacks: [{ threadAttributed: true, callStackRootFrames: Array.from({ length: frameBudget + 1 }, () => ({ sampleCount: 1 })) }],
  };
  assert.equal(validateRow(crash({ call_stack: wide }), today), null);
  wide.callStacks[0].callStackRootFrames.pop();
  assert.notEqual(validateRow(crash({ call_stack: wide }), today), null);
  let frame: Frame = { sampleCount: 1 };
  for (let depth = 0; depth < maxDepth; depth++) frame = { sampleCount: 1, subFrames: [frame] };
  const deep = { callStackPerThread: true, callStacks: [{ threadAttributed: true, callStackRootFrames: [frame] }] };
  assert.equal(validateRow(crash({ call_stack: deep }), today), null);
});

Deno.test("a stack too big for the database is left off and the report kept", () => {
  // Inside the frame budget, but 300 threads with long names come to about 75 KB.
  const frame = (index: number) => ({
    binaryName: "A".repeat(64),
    binaryUUID: `00000000-0000-4000-8000-${index.toString().padStart(12, "0")}`,
    offsetIntoBinaryTextSegment: 2 ** 40 - 1,
    sampleCount: 999_999,
  });
  const wide = {
    callStackPerThread: true,
    callStacks: Array.from({ length: frameBudget }, (_, index) => ({ threadAttributed: index === 0, callStackRootFrames: [frame(index)] })),
  };
  assert.ok(JSON.stringify(wide).length > maxStackBytes);
  const row = validateRow(crash({ call_stack: wide }), today);
  assert.notEqual(row, null);
  assert.equal(row?.type === "diagnostic" ? row.call_stack : "not a diagnostic", null);
  assert.equal(row?.type === "diagnostic" ? row.kind : "", "crash");

  const fits = { callStackPerThread: true, callStacks: wide.callStacks.slice(0, 100) };
  const kept = validateRow(crash({ call_stack: fits }), today);
  assert.deepEqual(kept?.type === "diagnostic" ? kept.call_stack : null, fits);
});

Deno.test("a batch keeps the rows that fit and counts the rest", () => {
  const checked = validateBatch({ rows: [crash(), { type: "diagnostic" }, exits(), "x"] }, today);
  assert.deepEqual(checked?.rows.length, 2);
  assert.equal(checked?.refused, 2);
  assert.equal(validateBatch({ rows: Array.from({ length: maxRows + 1 }, crash) }, today), null);
  assert.equal(validateBatch({ rows: [] }, today), null);
  assert.equal(validateBatch([crash()], today), null);
  assert.equal(validateBatch({ rows: [crash()], device: "x" }, today), null);
});

Deno.test("keys come from Supabase's JSON of named keys", () => {
  assert.deepEqual(keysIn('{"default":"sb_publishable_abc","old":"sb_publishable_def"}'), ["sb_publishable_abc", "sb_publishable_def"]);
  assert.deepEqual(keysIn(undefined), []);
  assert.deepEqual(keysIn("sb_publishable_abc"), []);
  assert.deepEqual(keysIn('["a"]'), []);
});

// The session and day rows the app's tests encode and these check: testdata/rows.json.
const later = new Date("2026-12-24T12:00:00Z");
const [sessionRow, dayRow] = fixture.rows as Record<string, unknown>[];
const session = (extra: Record<string, unknown> = {}) => ({ ...sessionRow, ...extra });
const daily = (extra: Record<string, unknown> = {}) => ({ ...dayRow, ...extra });
const buckets = ["0", "1", "2", "3-5", "6+"];
const countKeys = ["drops", "drops_in_call", "drops_in_background", "audio_interruptions", "server_restarts"];
const flagKeys = ["keepalive_failed", "handshakes_rejected", "udp_send_failed", "proxy_used", "ipv6_only", "vpn_rule"];

Deno.test("the app's session and day rows go through unchanged", () => {
  assert.deepEqual(validateBatch(fixture, later), { rows: fixture.rows, refused: 0 });
});

Deno.test("a session's and a day's words are only the known ones", () => {
  const cases: [(extra: Record<string, unknown>) => Record<string, unknown>, string, string[]][] = [
    [session, "length", ["lt5m", "5-30m", "30m-2h", "2-6h", "gt6h"]],
    [session, "end_reason", ["hotspot_off", "idle", "low_battery", "unplugged", "by_you", "ios_ended", "crash", "unknown"]],
    [session, "devices_peak", buckets],
    [session, "tcp_failed_share", ["none", "lt1", "1-10", "gt10"]],
    [session, "dns", ["cloudflare", "cloudflare_malware", "quad9", "adguard", "controld", "other"]],
    [session, "data", ["lt1g", "1-10g", "10-50g", "gt50g"]],
    [daily, "devices_set_up", buckets],
    [daily, "days_until_expiry", ["0-1", "2-3", "4-7", "gt7", "unknown"]],
  ];
  for (const [row, key, words] of cases) {
    for (const word of words) assert.deepEqual(validateRow(row({ [key]: word }), later), row({ [key]: word }), `${key} ${word}`);
    for (const bad of ["", "nope", "1.1.1.1", words[0] + " ", 2, null, true, [words[0]]]) {
      assert.equal(validateRow(row({ [key]: bad }), later), null, `${key} ${JSON.stringify(bad)}`);
    }
  }
});

Deno.test("a session's counts are whole numbers from 0 to 50", () => {
  const base = { drops: 50, drops_in_call: 0, drops_in_background: 0 };
  for (const key of countKeys) {
    for (const good of [0, 50]) {
      const row = session({ ...base, ...(key === "drops" && good === 0 ? { drops_in_call: 0 } : {}), [key]: good });
      assert.deepEqual(validateRow(row, later), row, `${key} ${good}`);
    }
    for (const bad of [-1, 51, 1.5, "1", null, true]) {
      assert.equal(validateRow(session({ ...base, [key]: bad }), later), null, `${key} ${JSON.stringify(bad)}`);
    }
  }
});

Deno.test("drops in a call or in the background are no more than the drops", () => {
  assert.notEqual(validateRow(session({ drops: 3, drops_in_call: 3, drops_in_background: 3 }), later), null);
  assert.equal(validateRow(session({ drops: 3, drops_in_call: 4, drops_in_background: 0 }), later), null);
  assert.equal(validateRow(session({ drops: 3, drops_in_call: 0, drops_in_background: 4 }), later), null);
});

Deno.test("a session's yes-or-noes are booleans", () => {
  for (const key of flagKeys) {
    for (const good of [true, false]) assert.deepEqual(validateRow(session({ [key]: good }), later), session({ [key]: good }), key);
    for (const bad of ["true", "false", 0, 1, null]) {
      assert.equal(validateRow(session({ [key]: bad }), later), null, `${key} ${JSON.stringify(bad)}`);
    }
  }
});

Deno.test("a session or day row has exactly its keys: none missing, none more", () => {
  for (const full of [session(), daily()]) {
    for (const key of Object.keys(full)) {
      const row: Record<string, unknown> = { ...full };
      delete row[key];
      assert.equal(validateRow(row, later), null, `without ${key}`);
      // As many keys as it should have, one of them another.
      assert.equal(validateRow({ ...row, device_name: "x" }, later), null, `with device_name for ${key}`);
    }
    for (const extra of ["id", "ip", "install_id", "call_stack", "__proto__x"]) {
      assert.equal(validateRow({ ...full, [extra]: 1 }, later), null, `with ${extra}`);
    }
  }
  assert.equal(validateRow(session({ devices_set_up: "1" }), later), null, "a day's key on a session");
  assert.equal(validateRow(daily({ dns: "quad9" }), later), null, "a session's key on a day");
});

Deno.test("a session and a day row come from the same sources and days as the other rows", () => {
  for (const row of [session, daily]) {
    for (
      const change of [{ app_version: "1.17 (3)" }, { ios_major: 25 }, { iphone_family: "iPhone17,1" }, { day: "2026-12-01" }, {
        day: "2026-12-26",
      }]
    ) {
      assert.equal(validateRow(row(change), later), null, JSON.stringify(change));
    }
    assert.notEqual(validateRow(row({ iphone_family: "other", day: "2026-12-09" }), later), null);
  }
});
