// What a stats row may hold, checked again on the server. Mirrors the app's Sources/Stats.swift:
// a row that doesn't fit is refused on its own, and the rest of the batch still goes in.
//
// Nothing here reads who sent the batch. A row carries no address, no time finer than the day and
// no ID of the iPhone, and the call stacks are rebuilt from the few keys symbolication needs.

export const maxBodyBytes = 512 * 1024;
export const maxRows = 50;
export const maxCount = 100_000;
export const frameBudget = 300;
export const maxDepth = 128;
/// The most a stack may take as JSON. The app keeps its own under 40 KB; the database stores it as
/// jsonb, up to about a third bigger, under a 64 KB cap. A bigger one is left off and the report kept.
export const maxStackBytes = 44 * 1024;
/// The oldest a row's day may be (the app keeps rows 14 days) and the furthest ahead (time zones).
export const daysBack = 15;
export const daysAhead = 1;

const versionPattern = /^\d{1,3}\.\d{1,3}(\.\d{1,3})?$/;
const dayPattern = /^\d{4}-\d{2}-\d{2}$/;
const familyPattern = /^iPhone\d{1,2}$/;
const binaryNamePattern = /^[A-Za-z0-9_+-]{1,64}(\.dylib)?$/;
const uuidPattern = /^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$/;

const kinds = new Set(["crash", "hang", "cpu", "disk_write", "launch"]);
const hangLengths = new Set(["lt1s", "1-3s", "3-10s", "gt10s"]);
export const backgroundKeys = [
  "normal",
  "abnormal",
  "watchdog",
  "cpu_limit",
  "memory_limit",
  "memory_pressure",
  "suspended_with_locked_file",
  "bad_access",
  "illegal_instruction",
  "task_assertion_timeout",
] as const;
export const foregroundKeys = ["normal", "abnormal", "watchdog", "memory_limit", "bad_access", "illegal_instruction"] as const;

const diagnosticKeys = new Set([
  "type",
  "day",
  "app_version",
  "ios_major",
  "iphone_family",
  "kind",
  "exception_type",
  "exception_code",
  "signal",
  "hang_length",
  "call_stack",
]);
const exitsKeys = new Set(["type", "day", "app_version", "ios_major", "iphone_family", "background", "foreground"]);

export type Frame = {
  binaryName?: string;
  binaryUUID?: string;
  offsetIntoBinaryTextSegment?: number;
  sampleCount?: number;
  subFrames?: Frame[];
};
export type CallStack = {
  callStackPerThread: boolean;
  callStacks: { threadAttributed: boolean; callStackRootFrames: Frame[] }[];
};
export type Diagnostic = {
  type: "diagnostic";
  day: string;
  app_version: string;
  ios_major: number;
  iphone_family: string;
  kind: string;
  exception_type: number | null;
  exception_code: number | null;
  signal: number | null;
  hang_length: string | null;
  call_stack: CallStack | null;
};
export type DailyExits = {
  type: "daily_exits";
  day: string;
  app_version: string;
  ios_major: number;
  iphone_family: string;
  background: Record<string, number>;
  foreground: Record<string, number>;
};
export type Row = Diagnostic | DailyExits;

type Json = Record<string, unknown>;

function isObject(value: unknown): value is Json {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isInt(value: unknown, min: number, max: number): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= min && value <= max;
}

/// A day as yyyy-MM-dd that's a real date, from `daysBack` days before `today` to `daysAhead` after.
export function isDay(value: unknown, today: Date): value is string {
  if (typeof value !== "string" || !dayPattern.test(value)) return false;
  const time = Date.parse(value + "T00:00:00Z");
  if (Number.isNaN(time) || new Date(time).toISOString().slice(0, 10) !== value) return false;
  const start = Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), today.getUTCDate());
  const day = 86_400_000;
  return time >= start - daysBack * day && time <= start + daysAhead * day;
}

function sameKeys(row: Json, allowed: Set<string>): boolean {
  return Object.keys(row).every((key) => allowed.has(key));
}

function source(row: Json, today: Date): boolean {
  return isDay(row.day, today) &&
    typeof row.app_version === "string" && versionPattern.test(row.app_version) &&
    isInt(row.ios_major, 26, 40) &&
    typeof row.iphone_family === "string" && (familyPattern.test(row.iphone_family) || row.iphone_family === "other");
}

function optionalInt(value: unknown, min: number, max: number): number | null | undefined {
  if (value === undefined || value === null) return null;
  return isInt(value, min, max) ? value : undefined;
}

/// One row as the app sends it, or nil when it doesn't fit.
export function validateRow(value: unknown, today: Date): Row | null {
  if (!isObject(value) || !source(value, today)) return null;
  const base = {
    day: value.day as string,
    app_version: value.app_version as string,
    ios_major: value.ios_major as number,
    iphone_family: value.iphone_family as string,
  };
  if (value.type === "diagnostic") {
    if (!sameKeys(value, diagnosticKeys) || typeof value.kind !== "string" || !kinds.has(value.kind)) return null;
    const exceptionType = optionalInt(value.exception_type, -2_147_483_648, 2_147_483_647);
    const signal = optionalInt(value.signal, -2_147_483_648, 2_147_483_647);
    if (exceptionType === undefined || signal === undefined) return null;
    // An exception code is 64 bits, more than JSON's numbers hold exactly: one that lost its
    // digits on the way is kept as unknown, not refused.
    const code = value.exception_code;
    if (code !== undefined && code !== null && typeof code !== "number") return null;
    const exceptionCode = typeof code === "number" && Number.isSafeInteger(code) ? code : null;
    let hangLength: string | null = null;
    if (value.hang_length !== undefined && value.hang_length !== null) {
      if (value.kind !== "hang" || typeof value.hang_length !== "string" || !hangLengths.has(value.hang_length)) return null;
      hangLength = value.hang_length;
    }
    let callStack: CallStack | null = null;
    if (value.call_stack !== undefined && value.call_stack !== null) {
      callStack = validateCallStack(value.call_stack);
      if (callStack === null) return null;
      if (new TextEncoder().encode(JSON.stringify(callStack)).length > maxStackBytes) callStack = null;
    }
    return {
      type: "diagnostic",
      ...base,
      kind: value.kind,
      exception_type: exceptionType,
      exception_code: exceptionCode,
      signal,
      hang_length: hangLength,
      call_stack: callStack,
    };
  }
  if (value.type === "daily_exits") {
    if (!sameKeys(value, exitsKeys)) return null;
    const background = counts(value.background, backgroundKeys);
    const foreground = counts(value.foreground, foregroundKeys);
    if (background === null || foreground === null) return null;
    return { type: "daily_exits", ...base, background, foreground };
  }
  return null;
}

function counts(value: unknown, keys: readonly string[]): Record<string, number> | null {
  if (!isObject(value) || Object.keys(value).length !== keys.length) return null;
  const result: Record<string, number> = {};
  for (const key of keys) {
    if (!isInt(value[key], 0, maxCount)) return null;
    result[key] = value[key] as number;
  }
  return result;
}

/// A call stack in MetricKit's layout, rebuilt from only the keys the app sends. Nil when it holds
/// anything else, more than `frameBudget` frames, or frames deeper than `maxDepth`.
export function validateCallStack(value: unknown): CallStack | null {
  if (!isObject(value) || !sameKeys(value, new Set(["callStackPerThread", "callStacks"]))) return null;
  if (typeof value.callStackPerThread !== "boolean" || !Array.isArray(value.callStacks) || value.callStacks.length === 0) return null;
  const budget = { left: frameBudget };
  const callStacks: CallStack["callStacks"] = [];
  for (const thread of value.callStacks) {
    if (!isObject(thread) || !sameKeys(thread, new Set(["threadAttributed", "callStackRootFrames"]))) return null;
    if (typeof thread.threadAttributed !== "boolean") return null;
    const frames = validateFrames(thread.callStackRootFrames, 0, budget);
    if (frames === null || frames.length === 0) return null;
    callStacks.push({ threadAttributed: thread.threadAttributed, callStackRootFrames: frames });
  }
  return { callStackPerThread: value.callStackPerThread, callStacks };
}

const frameKeys = new Set(["binaryName", "binaryUUID", "offsetIntoBinaryTextSegment", "sampleCount", "subFrames"]);

function validateFrames(value: unknown, depth: number, budget: { left: number }): Frame[] | null {
  if (depth >= maxDepth || !Array.isArray(value)) return null;
  const frames: Frame[] = [];
  for (const item of value) {
    if (!isObject(item) || !sameKeys(item, frameKeys)) return null;
    budget.left -= 1;
    if (budget.left < 0) return null;
    const frame: Frame = {};
    if (item.binaryName !== undefined) {
      if (typeof item.binaryName !== "string" || !binaryNamePattern.test(item.binaryName)) return null;
      frame.binaryName = item.binaryName;
    }
    if (item.binaryUUID !== undefined) {
      if (typeof item.binaryUUID !== "string" || !uuidPattern.test(item.binaryUUID)) return null;
      frame.binaryUUID = item.binaryUUID;
    }
    if (item.offsetIntoBinaryTextSegment !== undefined) {
      if (!isInt(item.offsetIntoBinaryTextSegment, 0, 2 ** 40 - 1)) return null;
      frame.offsetIntoBinaryTextSegment = item.offsetIntoBinaryTextSegment;
    }
    if (item.sampleCount !== undefined) {
      if (!isInt(item.sampleCount, 0, 999_999)) return null;
      frame.sampleCount = item.sampleCount;
    }
    if (item.subFrames !== undefined) {
      const sub = validateFrames(item.subFrames, depth + 1, budget);
      if (sub === null || sub.length === 0) return null;
      frame.subFrames = sub;
    }
    frames.push(frame);
  }
  return frames;
}

export type Checked = { rows: Row[]; refused: number };

/// A batch `{"rows": [...]}`: the rows that fit, and how many didn't. Nil when it isn't a batch at
/// all or has more than `maxRows` rows.
export function validateBatch(value: unknown, today: Date): Checked | null {
  if (!isObject(value) || !sameKeys(value, new Set(["rows"])) || !Array.isArray(value.rows)) return null;
  if (value.rows.length === 0 || value.rows.length > maxRows) return null;
  const rows: Row[] = [];
  let refused = 0;
  for (const item of value.rows) {
    const row = validateRow(item, today);
    if (row === null) refused += 1;
    else rows.push(row);
  }
  return { rows, refused };
}

/// The keys in a `SUPABASE_PUBLISHABLE_KEYS` or `SUPABASE_SECRET_KEYS` value, a JSON object of
/// names to keys. Empty when it's missing or isn't one.
export function keysIn(json: string | undefined): string[] {
  if (!json) return [];
  try {
    const value = JSON.parse(json);
    return isObject(value) ? Object.values(value).filter((key): key is string => typeof key === "string" && key.length > 0) : [];
  } catch {
    return [];
  }
}
