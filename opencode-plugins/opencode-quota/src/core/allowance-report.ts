/**
 * The allowance report: the timeline readings the quota sampler recorded, priced against the
 * tokens OpenCode's history used in the same spans, through the pure estimate in
 * `./allowance.js`. Prices come from the shared models.dev resolver (`priceMessage`), except
 * DeepSeek Flash (peak hours), the Haiku long-context tier and Gemini Argon, whose rates the
 * resolver does not carry by tier; those use the usage-review plugin's tables. Messages are
 * placed by completion time when present, so a long request counts in the span it finished in.
 */
import { stat } from "node:fs/promises";
import { priceMessage } from "../lib/pricing-key.js";
import { readUsageMessagePages } from "../lib/opencode-storage.js";
import { tokenBucketsFromMessage, type TokenBuckets } from "../lib/token-buckets.js";
import {
  allowancePoolKey,
  buildAllowanceEstimate,
  poolOfModel,
  type AllowanceReport,
  type PricedMessageLite,
} from "./allowance.js";
import {
  allowanceHistoryPath,
  allowancePlansPath,
  planPriceLookup,
  readAllowancePlans,
  readAllowanceReadings,
} from "./allowance-history.js";

type Prices = { input: number; output: number; cacheRead: number; cacheWrite: number };

const DEEPSEEK_FLASH: Record<"peak" | "offPeak", Prices> = {
  offPeak: { input: 0.15, output: 0.6, cacheRead: 0.003, cacheWrite: 0 },
  peak: { input: 0.3, output: 1.2, cacheRead: 0.006, cacheWrite: 0 },
};
const HAIKU_SMALL: Prices = { input: 0.1, output: 0.5, cacheRead: 0.01, cacheWrite: 0.125 };
const HAIKU_LARGE: Prices = { input: 0.5, output: 2.5, cacheRead: 0.05, cacheWrite: 0.625 };
const GEMINI_ARGON: Prices = { input: 2, output: 10, cacheRead: 0.1, cacheWrite: 0 };

/** DeepSeek's peak hours (UTC, weekdays), mirroring the usage-review plugin's pricing. */
function isDeepSeekPeak(timestamp: number): boolean {
  const date = new Date(timestamp);
  const weekday = date.getUTCDay();
  if (weekday === 0 || weekday === 6) return false;
  const hour = date.getUTCHours();
  return (hour >= 1 && hour < 4) || (hour >= 6 && hour < 10);
}

function overrideCostUsd(
  modelID: string,
  createdMs: number,
  buckets: TokenBuckets,
): number | undefined {
  let prices: Prices | undefined;
  if (modelID === "deepseek-v4.1-flash") {
    prices = isDeepSeekPeak(createdMs) ? DEEPSEEK_FLASH.peak : DEEPSEEK_FLASH.offPeak;
  } else if (modelID === "claude-haiku-5-5") {
    const promptTokens = buckets.input + buckets.cache_read + buckets.cache_write;
    prices = promptTokens > 100_000 ? HAIKU_LARGE : HAIKU_SMALL;
  } else if (modelID === "gemini-4-argon") {
    prices = GEMINI_ARGON;
  }
  if (!prices) return undefined;
  return (
    (buckets.input * prices.input +
      (buckets.output + buckets.reasoning) * prices.output +
      buckets.cache_read * prices.cacheRead +
      buckets.cache_write * prices.cacheWrite) /
    1_000_000
  );
}

/** The last computed report, reused while the history and plans files are unchanged for 30 s. */
let cachedReport: { key: string; expiresMs: number; report: AllowanceReport } | undefined;

async function cacheKeyFor(files: { history: string; plans: string }): Promise<string> {
  const parts: string[] = [];
  for (const file of [files.history, files.plans]) {
    try {
      const info = await stat(file);
      parts.push(`${info.mtimeMs}:${info.size}`);
    } catch {
      parts.push("missing");
    }
  }
  return parts.join("|");
}

export async function allowanceReport(
  options: { nowMs?: number; historyFile?: string; plansFile?: string } = {},
): Promise<AllowanceReport> {
  const historyFile = options.historyFile ?? allowanceHistoryPath();
  const plansFile = options.plansFile ?? allowancePlansPath();
  const nowMs = options.nowMs ?? Date.now();
  const key = await cacheKeyFor({ history: historyFile, plans: plansFile });
  if (cachedReport?.key === key && nowMs < cachedReport.expiresMs) return cachedReport.report;
  const report = await computeAllowanceReport({ ...options, historyFile, plansFile });
  cachedReport = { key, expiresMs: Date.now() + 30_000, report };
  return report;
}

async function computeAllowanceReport(
  options: { nowMs?: number; historyFile?: string; plansFile?: string } = {},
): Promise<AllowanceReport> {
  const nowMs = options.nowMs ?? Date.now();
  const readings = await readAllowanceReadings(options.historyFile ?? allowanceHistoryPath(), nowMs);
  if (readings.length === 0) {
    return {
      generatedAtMs: nowMs,
      pools: [],
      notes: [
        "No allowance history yet. Readings are recorded whenever quota checks run; " +
          "use a subscription model for a while, then ask again.",
      ],
    };
  }

  const sinceMs = Math.min(...readings.map((reading) => reading.t));
  const untilMs = Math.max(...readings.map((reading) => reading.t));
  const messagesByPool = new Map<string, PricedMessageLite[]>();
  const pages = readUsageMessagePages({ sinceMs, untilMs, pageSize: 250 });
  for await (const page of pages) {
    for (const message of page) {
      const createdMs = message.time?.created;
      const completedMs = message.time?.completed;
      const atMs =
        typeof completedMs === "number" && completedMs > 0 ? completedMs : createdMs;
      if (typeof atMs !== "number" || !message.providerID || !message.modelID) continue;
      const buckets = tokenBucketsFromMessage(message);
      const priced = priceMessage(
        { providerID: message.providerID, modelID: message.modelID },
        buckets,
      );
      const costUsd =
        overrideCostUsd(message.modelID, atMs, buckets) ??
        (priced.kind === "priced" ? priced.usd : undefined);
      const pool = poolOfModel(message.providerID, message.modelID);
      const list = messagesByPool.get(allowancePoolKey(pool.providerId, pool.family)) ?? [];
      list.push({
        createdMs: atMs,
        providerID: message.providerID,
        modelID: message.modelID,
        ...(costUsd !== undefined ? { costUsd } : {}),
        input: buckets.input,
        output: buckets.output + buckets.reasoning,
        cacheRead: buckets.cache_read,
        cacheWrite: buckets.cache_write,
      });
      messagesByPool.set(allowancePoolKey(pool.providerId, pool.family), list);
    }
    await new Promise<void>((resolve) => setImmediate(resolve));
  }
  for (const list of messagesByPool.values()) list.sort((a, b) => a.createdMs - b.createdMs);

  const plans = await readAllowancePlans(options.plansFile ?? allowancePlansPath());
  return buildAllowanceEstimate({
    readings,
    messagesByPool,
    planPriceUsd: planPriceLookup(plans),
    nowMs,
  });
}
