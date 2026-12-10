/**
 * Local patch (port of `patches/lib-agy-cli-quota.js.patch`, which added
 * `dist/lib/agy-cli-quota.js` to the vendored upstream build): quota for the
 * Antigravity CLI (`agy`) login, whose credential lives in the desktop secret
 * service (`secret-tool lookup service gemini username antigravity`) rather
 * than in OpenCode's auth store. Upstream base: slkiser/opencode-quota
 * v6.3.0 (commit 9e1b654c68b90b9f5760c7207086ee49fc368f8a); MIT, see LICENSE.
 */
import { execFile } from "node:child_process";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";

import { type AccountResult, fetchError, type ProviderRow } from "../providers/contract.js";
import { AGY_FLAVOR, toAgyBuckets } from "./google-agy.js";
import { failureFacts, requestJson } from "./http.js";
import { isRecord, nonEmptyString } from "./json-guards.js";
import { deriveResolvedAuthIdentity } from "./resolved-auth-identity.js";
import type { GoogleAgyQuotaBucket } from "./types.js";

const execFileAsync = promisify(execFile);
const TOKEN_EXPIRY_SKEW_MS = 2 * 60_000;
const QUOTA_TIMEOUT_MS = 6_000;
const AGY_REFRESH_TIMEOUT_MS = 15_000;

/** The Antigravity CLI credential as `secret-tool` returns it. */
export type AgyCliCredential = {
  accessToken?: string;
  refreshToken?: string;
  expiresAt?: number;
  email?: string;
};

function resolveAgyBinary(): string {
  const localBin = join(homedir(), ".local", "bin", "agy");
  return existsSync(localBin) ? localBin : "agy";
}

export async function readAgyCliCredential(): Promise<AgyCliCredential | null> {
  try {
    const { stdout } = await execFileAsync(
      "secret-tool",
      ["lookup", "service", "gemini", "username", "antigravity"],
      { timeout: 3000 },
    );
    const parsed: unknown = JSON.parse(stdout.trim());
    const token = isRecord(parsed) ? parsed.token : undefined;
    if (!isRecord(token)) return null;
    const accessToken = nonEmptyString(token.access_token);
    const refreshToken = nonEmptyString(token.refresh_token);
    if (!accessToken && !refreshToken) return null;
    const expiryMs = Date.parse(nonEmptyString(token.expiry) ?? "");
    const email = isRecord(parsed) ? nonEmptyString(parsed.id_token_email) : undefined;
    return {
      accessToken,
      refreshToken,
      expiresAt: Number.isFinite(expiryMs) ? expiryMs : undefined,
      email,
    };
  } catch {
    return null;
  }
}

export async function hasAgyCliAuth(): Promise<boolean> {
  return (await readAgyCliCredential()) !== null;
}

export async function getAgyCliIdentity() {
  const cred = await readAgyCliCredential();
  if (!cred) return null;
  const principalValue = cred.email ?? cred.refreshToken ?? cred.accessToken;
  if (!principalValue) return null;
  return deriveResolvedAuthIdentity({
    providerId: "google-agy",
    principal: cred.email
      ? { kind: "stable-id", value: cred.email }
      : { kind: "credential", value: principalValue },
    qualifiers: ["agy-cli"],
  });
}

async function refreshViaAgyCli(): Promise<AgyCliCredential | null> {
  try {
    await execFileAsync(resolveAgyBinary(), ["models"], { timeout: AGY_REFRESH_TIMEOUT_MS });
    return await readAgyCliCredential();
  } catch {
    return null;
  }
}

async function requestAgyQuota(accessToken: string | undefined, timeoutMs?: number) {
  return requestJson(AGY_FLAVOR.quotaUrl, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${accessToken}`,
      ...AGY_FLAVOR.quotaHeaders(),
    },
    body: "{}",
    secrets: [accessToken],
    timeoutMs: timeoutMs ?? QUOTA_TIMEOUT_MS,
  });
}

export async function fetchAgyCliAccount(
  cred: AgyCliCredential,
  toRow: (bucket: GoogleAgyQuotaBucket) => ProviderRow | undefined,
  requestTimeoutMs?: number,
): Promise<AccountResult> {
  const accountName = cred.email ? `Google AGY (${cred.email})` : "Google AGY (CLI)";
  let activeCred = cred;
  const expired =
    !activeCred.accessToken ||
    activeCred.expiresAt === undefined ||
    activeCred.expiresAt <= Date.now() + TOKEN_EXPIRY_SKEW_MS;
  if (expired) {
    const refreshed = await refreshViaAgyCli();
    if (refreshed?.accessToken) {
      activeCred = refreshed;
    } else if (!activeCred.accessToken) {
      return {
        name: accountName,
        login: "agy-cli",
        rows: [],
        errors: [fetchError("Antigravity CLI token expired; run `agy` to refresh")],
      };
    }
  }
  let reply = await requestAgyQuota(activeCred.accessToken, requestTimeoutMs);
  if (
    !reply.ok &&
    reply.failure.kind === "http" &&
    (reply.failure.status === 401 || reply.failure.status === 403)
  ) {
    const refreshed = await refreshViaAgyCli();
    if (refreshed?.accessToken) {
      activeCred = refreshed;
      reply = await requestAgyQuota(activeCred.accessToken, requestTimeoutMs);
    }
  }
  if (!reply.ok) {
    const { failure } = reply;
    const message =
      failure.kind === "timeout"
        ? "API timeout"
        : failure.kind === "http"
          ? `Google AGY quota API error: ${failure.status}`
          : failure.detail;
    const code =
      failure.kind === "http" && (failure.status === 401 || failure.status === 403)
        ? "login_expired"
        : failure.code;
    return {
      name: accountName,
      login: "agy-cli",
      rows: [],
      errors: [fetchError(message, failureFacts(failure, code))],
    };
  }
  try {
    const buckets = toAgyBuckets(reply.json, {
      sourceKey: "agy-cli",
      email: activeCred.email,
    });
    const rows = buckets.flatMap((bucket) => toRow(bucket) ?? []);
    return {
      name: accountName,
      login: "agy-cli",
      rows,
      errors: [],
    };
  } catch (err) {
    return {
      name: accountName,
      login: "agy-cli",
      rows: [],
      errors: [fetchError(err instanceof Error ? err.message : String(err))],
    };
  }
}
