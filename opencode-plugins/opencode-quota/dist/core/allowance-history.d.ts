import { type AllowanceReading, type PlanPriceLookup } from "./allowance.js";
import type { QuotaSnapshot } from "./types.js";
/** Where the readings live: beside the store's snapshot file. */
export declare function allowanceHistoryPath(): string;
/** Where the user keeps monthly plan prices (USD), beside the history. */
export declare function allowancePlansPath(): string;
export type AllowancePlans = {
    defaults?: Record<string, number>;
    accounts?: Record<string, number>;
};
/** The plan prices file, or empty when it is missing or does not parse. */
export declare function readAllowancePlans(file?: string): Promise<AllowancePlans>;
/** The lookup the estimate uses: the account's own price, the provider default, then a guess. */
export declare function planPriceLookup(plans: AllowancePlans): PlanPriceLookup;
/**
 * One snapshot's percent rows as timeline readings. Each row is stamped at its provider's
 * fetch time (`okAtMs`), so a saved snapshot re-published later keeps the moment its percent
 * was actually measured.
 */
export declare function readingsFromSnapshot(snapshot: QuotaSnapshot): AllowanceReading[];
/** Every reading in the retention window, oldest first; unreadable lines are skipped. */
export declare function readAllowanceReadings(file?: string, nowMs?: number): Promise<AllowanceReading[]>;
/**
 * Appends readings whose percent or reset changed since the file's last line for their series.
 * Runs under the history file's lock; signatures are recorded only after the append lands, so
 * a failed write is retried by the next snapshot instead of being lost.
 */
export declare function appendAllowanceReadings(snapshot: QuotaSnapshot, file?: string): Promise<number>;
