/**
 * The allowance timeline's storage: one JSON line per quota reading, appended whenever a new
 * quota snapshot is published, plus the plan prices the dollar conversion needs.
 *
 * A reading is one percent row of one subscription pool at one moment: when the percent was
 * fetched (the provider's own fetch time, never a later snapshot's assembly time), the
 * provider, account and family, the window, the percent remaining and when that window resets.
 * Unchanged rows are not appended again — signatures are seeded from the file's tail, so a
 * restart or a second process does not re-append the same percent at a later time — and a
 * signature is recorded only after its append landed. Appends and compaction run under the
 * same file lock the snapshot file uses. The file lives beside the store's snapshot
 * (`allowance-history.jsonl` in the opencode-quota state directory); readings older than the
 * retention window are ignored on read and dropped when the file is next compacted.
 *
 * Plan prices are the user's own input, kept in `allowance-plans.json` in the same directory:
 * `{ "defaults": { "<providerId>": USD }, "accounts": { "<providerId>|<account>": USD } }`
 * with the monthly price. Only when neither names a pool does a built-in guess apply
 * (an OpenAI login naming a Plus plan is $20/mo); a pool without a price still reports its
 * percent-per-API-dollar rate, just not a dollar multiplier. Account keys name the account as
 * the provider shows it, which can drift when logins change.
 */
import { appendFile, mkdir, readFile, rename, stat, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { withFileLock } from "../lib/file-lock.js";
import { isRecord } from "../lib/json-guards.js";
import { getOpencodeRuntimeDirs } from "../lib/opencode-runtime-paths.js";
import { familyOfRow, type AllowanceReading, type PlanPriceLookup } from "./allowance.js";
import { safeDetail } from "./redact.js";
import type { QuotaSnapshot, QuotaWindow } from "./types.js";
import { isQuotaWindow } from "./windows.js";

const HISTORY_MAX_AGE_MS = 60 * 24 * 60 * 60_000;
const COMPACT_ABOVE_BYTES = 8_000_000;
const ACCOUNT_MAX_LENGTH = 120;
const APPEND_LOCK_WAIT_MS = 2_000;

/** Where the readings live: beside the store's snapshot file. */
export function allowanceHistoryPath(): string {
  return join(getOpencodeRuntimeDirs().stateDir, "opencode-quota", "allowance-history.jsonl");
}

/** Where the user keeps monthly plan prices (USD), beside the history. */
export function allowancePlansPath(): string {
  return join(getOpencodeRuntimeDirs().stateDir, "opencode-quota", "allowance-plans.json");
}

export type AllowancePlans = {
  defaults?: Record<string, number>;
  accounts?: Record<string, number>;
};

function priceRecord(value: unknown): Record<string, number> | undefined {
  if (!isRecord(value)) return undefined;
  const prices: Record<string, number> = {};
  for (const [key, price] of Object.entries(value)) {
    if (typeof price === "number" && Number.isFinite(price) && price > 0) prices[key] = price;
  }
  return Object.keys(prices).length > 0 ? prices : undefined;
}

/** The plan prices file, or empty when it is missing or does not parse. */
export async function readAllowancePlans(
  file: string = allowancePlansPath(),
): Promise<AllowancePlans> {
  let data: unknown;
  try {
    data = JSON.parse(await readFile(file, "utf8"));
  } catch {
    return {};
  }
  if (!isRecord(data)) return {};
  const defaults = priceRecord(data.defaults);
  const accounts = priceRecord(data.accounts);
  return {
    ...(defaults ? { defaults } : {}),
    ...(accounts ? { accounts } : {}),
  };
}

/** The lookup the estimate uses: the account's own price, the provider default, then a guess. */
export function planPriceLookup(plans: AllowancePlans): PlanPriceLookup {
  return (providerId, account) => {
    if (account !== undefined) {
      const own = plans.accounts?.[`${providerId}|${account}`];
      if (own !== undefined) return own;
    }
    const fallback = plans.defaults?.[providerId];
    if (fallback !== undefined) return fallback;
    if (providerId === "openai" && account !== undefined && /plus/i.test(account)) return 20;
    return undefined;
  };
}

/** The shown account name without the volatile active marker the providers append. */
function stableAccount(account: string): string {
  return safeDetail(account, ACCOUNT_MAX_LENGTH).replace(/\s*\(active\)$/i, "");
}

/**
 * One snapshot's percent rows as timeline readings. Each row is stamped at its provider's
 * fetch time (`okAtMs`), so a saved snapshot re-published later keeps the moment its percent
 * was actually measured.
 */
export function readingsFromSnapshot(snapshot: QuotaSnapshot): AllowanceReading[] {
  const readings: AllowanceReading[] = [];
  for (const provider of snapshot.providers) {
    const fetchedAt = provider.okAtMs ?? snapshot.generatedAtMs;
    for (const row of provider.rows) {
      if (row.type !== "quota") continue;
      if (typeof row.percentRemaining !== "number" || !Number.isFinite(row.percentRemaining)) {
        continue;
      }
      if (row.window === undefined || !isQuotaWindow(row.window)) continue;
      const resetsAt =
        row.resetsAt !== undefined && Number.isFinite(Date.parse(row.resetsAt))
          ? row.resetsAt
          : undefined;
      readings.push({
        t: fetchedAt,
        providerId: row.providerId,
        ...(row.account === undefined ? {} : { account: stableAccount(row.account) }),
        family: familyOfRow(row.providerId, row.id, row.window),
        rowId: row.id,
        window: row.window satisfies QuotaWindow,
        percentRemaining: row.percentRemaining,
        ...(resetsAt ? { resetsAt } : {}),
      });
    }
  }
  return readings;
}

/** The last appended signature per series in this process (seeded from the file, see below). */
const appendedSignatures = new Map<string, string>();
const seededFiles = new Set<string>();

function signature(reading: AllowanceReading): string {
  return `${reading.rowId ?? ""}|${reading.percentRemaining}|${reading.resetsAt ?? ""}`;
}

function seriesKey(reading: AllowanceReading): string {
  return `${reading.providerId}\0${reading.account ?? ""}\0${reading.family}\0${reading.rowId ?? ""}\0${reading.window}`;
}

function parseReading(value: unknown): AllowanceReading | undefined {
  if (!isRecord(value)) return undefined;
  const { t, providerId, account, family, rowId, window, percentRemaining, resetsAt } = value;
  if (
    typeof t !== "number" ||
    !Number.isFinite(t) ||
    typeof providerId !== "string" ||
    typeof percentRemaining !== "number" ||
    !Number.isFinite(percentRemaining) ||
    typeof window !== "string" ||
    !isQuotaWindow(window)
  ) {
    return undefined;
  }
  return {
    t,
    providerId,
    ...(typeof account === "string" ? { account: safeDetail(account, ACCOUNT_MAX_LENGTH) } : {}),
    family: typeof family === "string" ? family : "",
    ...(typeof rowId === "string" ? { rowId } : {}),
    window,
    percentRemaining,
    ...(typeof resetsAt === "string" && Number.isFinite(Date.parse(resetsAt)) ? { resetsAt } : {}),
  };
}

function parseLines(text: string): AllowanceReading[] {
  return text.split("\n").flatMap((line) => {
    if (!line.trim()) return [];
    let parsed: unknown;
    try {
      parsed = JSON.parse(line) as unknown;
    } catch {
      return [];
    }
    const reading = parseReading(parsed);
    return reading ? [reading] : [];
  });
}

/** Every reading in the retention window, oldest first; unreadable lines are skipped. */
export async function readAllowanceReadings(
  file: string = allowanceHistoryPath(),
  nowMs: number = Date.now(),
): Promise<AllowanceReading[]> {
  let text: string;
  try {
    text = await readFile(file, "utf8");
  } catch {
    return [];
  }
  const earliest = nowMs - HISTORY_MAX_AGE_MS;
  return parseLines(text)
    .filter((reading) => reading.t >= earliest)
    .sort((a, b) => a.t - b.t);
}

/** Seeds this process's signatures from the file tail, so restarts do not re-append old percents. */
async function seedSignatures(file: string): Promise<void> {
  if (seededFiles.has(file)) return;
  seededFiles.add(file);
  let text: string;
  try {
    text = await readFile(file, "utf8");
  } catch {
    return;
  }
  for (const reading of parseLines(text)) {
    appendedSignatures.set(seriesKey(reading), signature(reading));
  }
}

/**
 * Appends readings whose percent or reset changed since the file's last line for their series.
 * Runs under the history file's lock; signatures are recorded only after the append lands, so
 * a failed write is retried by the next snapshot instead of being lost.
 */
export async function appendAllowanceReadings(
  snapshot: QuotaSnapshot,
  file: string = allowanceHistoryPath(),
): Promise<number> {
  return withFileLock(
    `${file}.lock`,
    async (fence) => {
      await seedSignatures(file);
      const fresh = readingsFromSnapshot(snapshot).filter(
        (reading) => appendedSignatures.get(seriesKey(reading)) !== signature(reading),
      );
      if (fresh.length === 0) return 0;
      await mkdir(dirname(file), { recursive: true, mode: 0o700 });
      await appendFile(file, `${fresh.map((r) => JSON.stringify(r)).join("\n")}\n`, {
        encoding: "utf8",
        mode: 0o600,
      });
      await fence();
      for (const reading of fresh) appendedSignatures.set(seriesKey(reading), signature(reading));
      // Keep the file bounded: once past the cap, rewrite it (temp file, then rename) without
      // expired readings, under the same lock so concurrent appends are not lost.
      try {
        if ((await stat(file)).size > COMPACT_ABOVE_BYTES) {
          const kept = await readAllowanceReadings(file, snapshot.generatedAtMs);
          const temporary = `${file}.tmp`;
          await writeFile(temporary, `${kept.map((r) => JSON.stringify(r)).join("\n")}\n`, {
            encoding: "utf8",
            mode: 0o600,
          });
          await fence();
          await rename(temporary, file);
        }
      } catch {
        // Compaction is housekeeping; the append already landed.
      }
      return fresh.length;
    },
    {
      waitMs: APPEND_LOCK_WAIT_MS,
      busyMessage: `another process holds ${file}.lock; allowance readings were not recorded`,
    },
  );
}
