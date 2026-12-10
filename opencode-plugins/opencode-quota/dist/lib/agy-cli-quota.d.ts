import { type AccountResult, type ProviderRow } from "../providers/contract.js";
import type { GoogleAgyQuotaBucket } from "./types.js";
/** The Antigravity CLI credential as `secret-tool` returns it. */
export type AgyCliCredential = {
    accessToken?: string;
    refreshToken?: string;
    expiresAt?: number;
    email?: string;
};
export declare function readAgyCliCredential(): Promise<AgyCliCredential | null>;
export declare function hasAgyCliAuth(): Promise<boolean>;
export declare function getAgyCliIdentity(): Promise<import("./resolved-auth-identity.js").ResolvedAuthIdentity | null>;
export declare function fetchAgyCliAccount(cred: AgyCliCredential, toRow: (bucket: GoogleAgyQuotaBucket) => ProviderRow | undefined, requestTimeoutMs?: number): Promise<AccountResult>;
