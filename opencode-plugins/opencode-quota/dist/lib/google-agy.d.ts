import type { GoogleQuotaFlavor } from "./google-oauth-quota.js";
import type { GoogleAgyAuthSourceKey, GoogleAgyQuotaBucket, GoogleAgyQuotaSummaryResponse } from "./types.js";
export declare const AGY_AUTH_KEYS: readonly ["google", "google-agy", "opencode-agy-auth", "google-agy-auth"];
type AgyBucketAccount = {
    sourceKey: GoogleAgyQuotaBucket["sourceKey"];
    email?: string;
};
export declare const AGY_FLAVOR: GoogleQuotaFlavor<GoogleAgyAuthSourceKey, GoogleAgyQuotaSummaryResponse, GoogleAgyQuotaBucket>;
/** Gemini before Claude/GPT before other families, then weekly before 5h. */
export declare function compareAgyBuckets(left: GoogleAgyQuotaBucket, right: GoogleAgyQuotaBucket): number;
/**
 * Rows of the grouped summary, or of the top-level buckets when no group has a
 * usable row. Duplicate rows keep the most constrained one.
 */
export declare function toAgyBuckets(response: unknown, account: AgyBucketAccount): GoogleAgyQuotaBucket[];
export {};
