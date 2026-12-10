import { fetchAgyCliAccount, getAgyCliIdentity, hasAgyCliAuth, readAgyCliCredential, } from "../lib/agy-cli-quota.js";
import { AGY_AUTH_KEYS, AGY_FLAVOR, compareAgyBuckets } from "../lib/google-agy.js";
import { parseProviderModelRef } from "../lib/provider-model-matching.js";
import { composeResolvedAuthIdentities } from "../lib/resolved-auth-identity.js";
import { FIVE_HOUR, keySlug, quotaRow, WEEKLY } from "./contract.js";
import { fetchGoogleProviderQuota, googleCachePolicy, isGoogleProviderAvailable, remainingCount, } from "./google-oauth-provider.js";
function formatFamilyLabel(family) {
    if (family === "Gemini Models")
        return "Gemini";
    if (family === "Claude and GPT models")
        return "Claude/GPT";
    return family;
}
/**
 * `<family>.<window>`, for example `claude_gpt.weekly`, labelled "Claude/GPT Weekly", with the
 * remaining count when AGY gives one (AGY does not name its unit).
 */
function agyRow(bucket) {
    const family = formatFamilyLabel(bucket.family);
    const familyKey = keySlug(family);
    if (!familyKey)
        return undefined;
    const slot = bucket.window === "weekly" ? WEEKLY : FIVE_HOUR;
    const remaining = remainingCount(bucket.remainingAmount, "unit");
    return {
        ...quotaRow({
            key: `${familyKey}.${slot.key}`,
            label: `${family} ${slot.label}`,
            window: slot.window,
            percentRemaining: bucket.percentRemaining,
            resetsAt: bucket.resetTimeIso,
        }),
        ...(remaining ? { remaining } : {}),
    };
}
const AGY_PROVIDER = {
    quota: AGY_FLAVOR,
    compareBuckets: compareAgyBuckets,
    row: agyRow,
};
/** An AGY runtime id, an `antigravity` ACP model, or an opencode-antigravity-auth model (`google/antigravity-…`). */
function isAgyModel(model) {
    const { providerId, modelId } = parseProviderModelRef(model);
    if (providerId === "antigravity")
        return true;
    if (providerId === "google")
        return modelId.startsWith("antigravity-");
    return AGY_AUTH_KEYS.includes(providerId);
}
const baseCachePolicy = googleCachePolicy(AGY_PROVIDER);
export const googleAgyProvider = {
    id: "google-agy",
    cachePolicy: {
        kind: "resolved-auth",
        resolveIdentity: async (ctx, cacheContext) => {
            // googleCachePolicy always returns the resolved-auth variant; the guard
            // only narrows the union for the type checker (the JS patch called it
            // directly).
            const [baseId, cliId] = await Promise.all([
                baseCachePolicy.kind === "resolved-auth"
                    ? baseCachePolicy.resolveIdentity(ctx, cacheContext)
                    : Promise.resolve(null),
                getAgyCliIdentity(),
            ]);
            if (baseId && cliId) {
                return composeResolvedAuthIdentities({
                    providerId: "google-agy",
                    identities: [baseId, cliId],
                });
            }
            return baseId ?? cliId;
        },
    },
    isAvailable: async (ctx) => (await isGoogleProviderAvailable(AGY_PROVIDER, ctx)) || (await hasAgyCliAuth()),
    matchesCurrentModel: isAgyModel,
    fetch: async (ctx) => {
        const [ocResult, cliCred] = await Promise.all([
            fetchGoogleProviderQuota(AGY_PROVIDER, ctx),
            readAgyCliCredential(),
        ]);
        const debug = [
            ...ocResult.debug,
            { key: "agy_cli_auth", value: cliCred ? "present" : "absent" },
        ];
        if (!cliCred) {
            return { ...ocResult, debug };
        }
        const requestTimeoutMs = ctx.config?.requestTimeoutMsConfigured
            ? ctx.config.requestTimeoutMs
            : undefined;
        const cliAccount = await fetchAgyCliAccount(cliCred, agyRow, requestTimeoutMs);
        return {
            attempted: true,
            accounts: [...ocResult.accounts, cliAccount],
            debug,
        };
    },
};
//# sourceMappingURL=google-agy.js.map