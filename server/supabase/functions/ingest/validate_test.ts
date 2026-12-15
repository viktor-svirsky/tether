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
