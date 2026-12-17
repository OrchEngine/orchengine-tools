/**
 * The allowance estimate: what each subscription pool's quota percent cost in plan dollars,
 * compared with what the same tokens would cost at real API prices.
 *
 * One percent of a pool's longest (anchor) window is worth `planPrice / 100` dollars when the
 * plan price is known; shorter windows (weekly, five-hour) are pacing caps on the same usage,
 * so their dollar value is calibrated per account from how the windows moved together. For an
 * interval where one model accounts for almost all of the pool's usage, the effective
 * multiplier is `subscription dollars consumed / that model's API dollars`; lower is cheaper.
 * Intervals mixing models are not attributed to anyone.
 *
 * Readings and messages are inputs, so the estimate is pure and testable; the history sampler
 * and the database reader live beside it (`allowance-history.ts`, `allowance-report.ts`).
 */
import type { QuotaWindow } from "./types.js";
export type AllowanceReading = {
    /** When the percent was fetched (epoch ms), not when the snapshot was assembled. */
    t: number;
    providerId: string;
    /** The account name as shown on the row; identity is only as stable as that name. */
    account?: string;
    /** The pool discriminator inside the provider ("" for a single-pool provider), e.g. "gemini". */
    family: string;
    /** The provider row this reading came from, when known. */
    rowId?: string;
    window: QuotaWindow;
    percentRemaining: number;
    /** ISO reset time; consecutive readings pair only inside one reset epoch. */
    resetsAt?: string;
};
export type PricedMessageLite = {
    createdMs: number;
    providerID: string;
    modelID: string;
    /** Real API price of this message in USD; undefined when the model has no price. */
    costUsd?: number;
    input: number;
    /** Output plus reasoning tokens. */
    output: number;
    cacheRead: number;
    cacheWrite: number;
};
export type AllowanceChange = {
    direction: "up" | "down";
    /** What is being compared: dollar multipliers, or percent-per-API-dollar without a price. */
    unit: "multiplier" | "percentPerApiUsd";
    from: number;
    to: number;
    atMs: number;
};
export type AllowanceModelRow = {
    providerID: string;
    modelID: string;
    /** Median subscription dollars per API dollar over clean intervals; absent without a plan price. */
    multiplier?: number;
    /** The multiplier relative to the pool's baseline model (1 = baseline). */
    relativeMultiplier?: number;
    /** Median anchor-window percent consumed per API dollar (works without a plan price). */
    anchorPercentPerApiUsd?: number;
    /** Median anchor-window percent consumed per million processed tokens. */
    anchorPercentPerMillionTokens?: number;
    /** Clean intervals this model dominated. */
    observations: number;
    /** API-priced dollars and processed tokens over the anchor window's intervals. */
    apiUsd: number;
    tokens: number;
    priced: boolean;
    firstSeenMs?: number;
    lastSeenMs?: number;
    change?: AllowanceChange;
};
export type AllowancePoolReport = {
    key: string;
    providerId: string;
    family: string;
    label: string;
    planPriceUsd?: number;
    anchorWindow?: QuotaWindow;
    /** Estimated dollar value of 100% of each window summed over the pool's priced accounts. */
    windowValuesUsd: Partial<Record<QuotaWindow, number>>;
    /** True when an anchor window has no exact monthly dollar meaning and values are nominal. */
    anchorEstimated: boolean;
    models: AllowanceModelRow[];
    /** Share (0..1) of anchor subscription dollars no local model explains (other clients, phones). */
    unattributedShare?: number;
    intervals: number;
    cleanIntervals: number;
};
export type AllowanceReport = {
    generatedAtMs: number;
    fromMs?: number;
    toMs?: number;
    pools: AllowancePoolReport[];
    notes: string[];
};
/** Looks up a monthly plan price in USD for one login of one pool. */
export type PlanPriceLookup = (providerId: string, account: string | undefined, family: string) => number | undefined;
export declare function allowancePoolKey(providerId: string, family: string): string;
/**
 * The pool discriminator of a quota row: `google-agy.gemini.weekly` -> "gemini",
 * `anthropic.weekly_fable` -> "weekly_fable" (its own pool, window "week" notwithstanding),
 * `opencode-go.five_hour` -> "" (the segment names the window, not a pool).
 */
export declare function familyOfRow(providerId: string, rowId: string, window?: QuotaWindow): string;
/** The subscription pool a database message burns from, by its provider and model. */
export declare function poolOfModel(providerID: string, modelID: string): {
    providerId: string;
    family: string;
};
export declare function buildAllowanceEstimate(input: {
    readings: readonly AllowanceReading[];
    /** Database messages per pool key, each list sorted by creation time. */
    messagesByPool: ReadonlyMap<string, readonly PricedMessageLite[]>;
    planPriceUsd: PlanPriceLookup;
    nowMs: number;
    cleanShare?: number;
}): AllowanceReport;
