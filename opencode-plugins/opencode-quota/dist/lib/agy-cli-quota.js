import { execFile } from "node:child_process";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import { AGY_FLAVOR, compareAgyBuckets } from "./google-agy.js";
import { failureFacts, requestJson } from "./http.js";
import { nonEmptyString } from "./json-guards.js";
import { deriveResolvedAuthIdentity } from "./resolved-auth-identity.js";
import { fetchError } from "../providers/contract.js";

const execFileAsync = promisify(execFile);
const TOKEN_EXPIRY_SKEW_MS = 2 * 60_000;
const QUOTA_TIMEOUT_MS = 6_000;
const AGY_REFRESH_TIMEOUT_MS = 15_000;

function resolveAgyBinary() {
    const localBin = join(homedir(), ".local", "bin", "agy");
    return existsSync(localBin) ? localBin : "agy";
}

export async function readAgyCliCredential() {
    try {
        const { stdout } = await execFileAsync(
            "secret-tool",
            ["lookup", "service", "gemini", "username", "antigravity"],
            { timeout: 3000 },
        );
        const parsed = JSON.parse(stdout.trim());
        const token = parsed?.token;
        if (!token || typeof token !== "object")
            return null;
        const accessToken = nonEmptyString(token.access_token);
        const refreshToken = nonEmptyString(token.refresh_token);
        if (!accessToken && !refreshToken)
            return null;
        const expiryMs = Date.parse(nonEmptyString(token.expiry) ?? "");
        const email = nonEmptyString(parsed.id_token_email);
        return {
            accessToken,
            refreshToken,
            expiresAt: Number.isFinite(expiryMs) ? expiryMs : undefined,
            email,
        };
    }
    catch {
        return null;
    }
}

export async function hasAgyCliAuth() {
    return (await readAgyCliCredential()) !== null;
}

export async function getAgyCliIdentity() {
    const cred = await readAgyCliCredential();
    if (!cred)
        return null;
    const principalValue = cred.email ?? cred.refreshToken ?? cred.accessToken;
    if (!principalValue)
        return null;
    return deriveResolvedAuthIdentity({
        providerId: "google-agy",
        principal: cred.email
            ? { kind: "stable-id", value: cred.email }
            : { kind: "credential", value: principalValue },
        qualifiers: ["agy-cli"],
    });
}

async function refreshViaAgyCli() {
    try {
        await execFileAsync(resolveAgyBinary(), ["models"], { timeout: AGY_REFRESH_TIMEOUT_MS });
        return await readAgyCliCredential();
    }
    catch {
        return null;
    }
}

async function requestAgyQuota(accessToken, timeoutMs) {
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

export async function fetchAgyCliAccount(cred, toRow, requestTimeoutMs) {
    const accountName = cred.email ? `Google AGY (${cred.email})` : "Google AGY (CLI)";
    let activeCred = cred;
    const expired = !activeCred.accessToken ||
        activeCred.expiresAt === undefined ||
        activeCred.expiresAt <= Date.now() + TOKEN_EXPIRY_SKEW_MS;
    if (expired) {
        const refreshed = await refreshViaAgyCli();
        if (refreshed?.accessToken) {
            activeCred = refreshed;
        }
        else if (!activeCred.accessToken) {
            return {
                name: accountName,
                login: "agy-cli",
                rows: [],
                errors: [fetchError("Antigravity CLI token expired; run `agy` to refresh")],
            };
        }
    }
    let reply = await requestAgyQuota(activeCred.accessToken, requestTimeoutMs);
    if (!reply.ok && reply.failure.kind === "http" && (reply.failure.status === 401 || reply.failure.status === 403)) {
        const refreshed = await refreshViaAgyCli();
        if (refreshed?.accessToken) {
            activeCred = refreshed;
            reply = await requestAgyQuota(activeCred.accessToken, requestTimeoutMs);
        }
    }
    if (!reply.ok) {
        const { failure } = reply;
        const message = failure.kind === "timeout"
            ? "API timeout"
            : failure.kind === "http"
                ? `Google AGY quota API error: ${failure.status}`
                : failure.detail;
        const code = failure.kind === "http" && (failure.status === 401 || failure.status === 403)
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
        const buckets = AGY_FLAVOR.toBuckets(reply.json, {
            sourceKey: "agy-cli",
            ...(activeCred.email ? { email: activeCred.email } : {}),
        }).sort(compareAgyBuckets);
        const rows = buckets.flatMap((bucket) => toRow(bucket) ?? []);
        return {
            name: accountName,
            login: "agy-cli",
            rows,
            errors: [],
        };
    }
    catch (err) {
        return {
            name: accountName,
            login: "agy-cli",
            rows: [],
            errors: [fetchError(err instanceof Error ? err.message : String(err))],
        };
    }
}
