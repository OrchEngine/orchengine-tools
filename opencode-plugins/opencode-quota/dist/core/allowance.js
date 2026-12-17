const WINDOW_RANK = {
    hour: 0,
    five_hour: 1,
    day: 2,
    week: 3,
    month: 4,
};
/** Nominal share of a monthly plan one whole window represents, when nothing longer calibrates it. */
const NOMINAL_WINDOW_SHARE = {
    hour: 1 / 24 / 30.44,
    five_hour: 5 / 24 / 30.44,
    day: 1 / 30.44,
    week: 7 / 30.44,
    month: 1,
};
/** Row-id segments that name a window itself rather than a pool inside the provider. */
const WINDOW_WORDS = new Set([
    "five_hour",
    "hour",
    "hourly",
    "day",
    "daily",
    "week",
    "weekly",
    "month",
    "monthly",
    "year",
    "yearly",
    "rolling",
    "session",
    "rpm",
]);
const DEFAULT_CLEAN_SHARE = 0.9;
/** Recent observations compared with the preceding ones for a price-change flag. */
const RECENT_OBSERVATIONS = 3;
const PRIOR_OBSERVATIONS = 12;
const CHANGE_RATIO = 1.25;
/** Smallest interval a multiplier observation may rest on (rounding ticks are not evidence). */
const MIN_OBSERVATION_API_USD = 0.01;
const MIN_OBSERVATION_TOKENS = 1_000;
export function allowancePoolKey(providerId, family) {
    return family ? `${providerId}/${family}` : providerId;
}
function stripProviderPrefix(providerId, rowId) {
    return rowId.startsWith(`${providerId}.`) ? rowId.slice(providerId.length + 1) : rowId;
}
/**
 * The pool discriminator of a quota row: `google-agy.gemini.weekly` -> "gemini",
 * `anthropic.weekly_fable` -> "weekly_fable" (its own pool, window "week" notwithstanding),
 * `opencode-go.five_hour` -> "" (the segment names the window, not a pool).
 */
export function familyOfRow(providerId, rowId, window) {
    const parts = stripProviderPrefix(providerId, rowId).split(".").filter(Boolean);
    if (parts.length > 1)
        return parts.slice(0, -1).join(".");
    const only = parts[0] ?? "";
    if (!only || WINDOW_WORDS.has(only) || only === window)
        return "";
    return only;
}
/** The subscription pool a database message burns from, by its provider and model. */
export function poolOfModel(providerID, modelID) {
    if (providerID === "antigravity" || providerID === "opencode-agy-auth") {
        return {
            providerId: "google-agy",
            family: modelID.startsWith("gemini") ? "gemini" : "claude_gpt",
        };
    }
    if (providerID === "opencode")
        return { providerId: "opencode-go", family: "" };
    if (providerID === "github-copilot")
        return { providerId: "copilot", family: "" };
    if (providerID === "codex" || providerID === "chatgpt") {
        return { providerId: "openai", family: "" };
    }
    return { providerId: providerID, family: "" };
}
function weightedMedian(values, weights) {
    if (values.length === 0)
        return undefined;
    const pairs = values
        .map((value, index) => ({ value, weight: weights[index] ?? 0 }))
        .sort((a, b) => a.value - b.value);
    const totalWeight = pairs.reduce((sum, pair) => sum + pair.weight, 0);
    if (totalWeight <= 0) {
        const sorted = pairs.map((pair) => pair.value);
        const middle = Math.floor(sorted.length / 2);
        return sorted.length % 2 === 1
            ? sorted[middle]
            : ((sorted[middle - 1] ?? 0) + (sorted[middle] ?? 0)) / 2;
    }
    let cumulative = 0;
    for (const pair of pairs) {
        cumulative += pair.weight;
        if (cumulative >= totalWeight / 2)
            return pair.value;
    }
    return pairs[pairs.length - 1]?.value;
}
function tallyInterval(messages, fromMs, toMs) {
    const byModel = new Map();
    // Messages arrive sorted by creation time; find the span by binary search.
    let lo = 0;
    let hi = messages.length;
    while (lo < hi) {
        const mid = Math.floor((lo + hi) / 2);
        if ((messages[mid]?.createdMs ?? 0) < fromMs)
            lo = mid + 1;
        else
            hi = mid;
    }
    for (let index = lo; index < messages.length; index += 1) {
        const message = messages[index];
        if (!message || message.createdMs >= toMs)
            break;
        const key = `${message.providerID}\n${message.modelID}`;
        const tally = byModel.get(key) ?? {
            providerID: message.providerID,
            modelID: message.modelID,
            apiUsd: 0,
            priced: false,
            tokens: 0,
        };
        if (message.costUsd !== undefined) {
            tally.apiUsd += message.costUsd;
            tally.priced = true;
        }
        tally.tokens += message.input + message.output + message.cacheRead + message.cacheWrite;
        byModel.set(key, tally);
    }
    return byModel;
}
function detectChange(series, times, unit) {
    if (series.length < RECENT_OBSERVATIONS + 3)
        return undefined;
    const recent = series.slice(-RECENT_OBSERVATIONS);
    const prior = series.slice(Math.max(0, series.length - RECENT_OBSERVATIONS - PRIOR_OBSERVATIONS), -RECENT_OBSERVATIONS);
    if (prior.length < 3)
        return undefined;
    const from = weightedMedian(prior, prior.map(() => 1));
    const to = weightedMedian(recent, recent.map(() => 1));
    if (from === undefined || to === undefined || from <= 0)
        return undefined;
    const ratio = to / from;
    const atMs = times[times.length - RECENT_OBSERVATIONS] ?? 0;
    if (ratio > CHANGE_RATIO)
        return { direction: "up", unit, from, to, atMs };
    if (ratio < 1 / CHANGE_RATIO)
        return { direction: "down", unit, from, to, atMs };
    return undefined;
}
/** A reset epoch's identity: its instant when parseable, else the raw stamp; missing never pairs. */
function epochKey(resetsAt) {
    if (resetsAt === undefined)
        return undefined;
    const parsed = Date.parse(resetsAt);
    return Number.isFinite(parsed) ? `ms:${parsed}` : `raw:${resetsAt}`;
}
export function buildAllowanceEstimate(input) {
    const cleanShare = input.cleanShare ?? DEFAULT_CLEAN_SHARE;
    const notes = [];
    // Consecutive readings of one series (provider, account, family, row, window) inside one
    // reset epoch pair into consumption intervals. A reading without a usable reset time never
    // pairs: the burn across a reset must not be attributed to anyone.
    const series = new Map();
    for (const reading of input.readings) {
        if (!Number.isFinite(reading.percentRemaining) || WINDOW_RANK[reading.window] === undefined) {
            continue;
        }
        const key = `${reading.providerId}\0${reading.account ?? ""}\0${reading.family}\0${reading.rowId ?? ""}\0${reading.window}`;
        const list = series.get(key) ?? [];
        list.push(reading);
        series.set(key, list);
    }
    const rawIntervals = [];
    const accountsByPool = new Map();
    // Per account: total percent movement per window, the calibration source.
    const totalsByAccount = new Map();
    const accountMeta = new Map();
    for (const list of series.values()) {
        const byTime = new Map();
        for (const reading of list)
            byTime.set(reading.t, reading);
        const sorted = [...byTime.values()].sort((a, b) => a.t - b.t);
        for (let index = 1; index < sorted.length; index += 1) {
            const previous = sorted[index - 1];
            const current = sorted[index];
            if (!previous || !current || current.t <= previous.t)
                continue;
            const previousEpoch = epochKey(previous.resetsAt);
            if (previousEpoch === undefined || previousEpoch !== epochKey(current.resetsAt))
                continue;
            const deltaPercent = previous.percentRemaining - current.percentRemaining;
            if (deltaPercent <= 0)
                continue;
            const poolKey = allowancePoolKey(current.providerId, current.family);
            rawIntervals.push({
                poolKey,
                providerId: current.providerId,
                family: current.family,
                ...(current.account === undefined ? {} : { account: current.account }),
                window: current.window,
                fromMs: previous.t,
                toMs: current.t,
                deltaPercent,
            });
            const accountKey = `${poolKey}\0${current.account ?? ""}`;
            const accounts = accountsByPool.get(poolKey) ?? new Map();
            accounts.set(current.account ?? "", current.account);
            accountsByPool.set(poolKey, accounts);
            accountMeta.set(accountKey, {
                providerId: current.providerId,
                family: current.family,
                ...(current.account === undefined ? {} : { account: current.account }),
            });
            const totals = totalsByAccount.get(accountKey) ?? new Map();
            totals.set(current.window, (totals.get(current.window) ?? 0) + deltaPercent);
            totalsByAccount.set(accountKey, totals);
        }
    }
    // Per-account calibration: the account's own longest window anchors it, shorter windows
    // convert by how much each window moved for this account over the whole history.
    const calibrationByAccount = new Map();
    const anchorByPool = new Map();
    const planPriceByPool = new Map();
    const windowValuesByPool = new Map();
    for (const [poolKey, accounts] of accountsByPool) {
        let planTotal;
        let pricedAccounts = 0;
        const poolWindowValues = {};
        let poolAnchor;
        for (const account of accounts.values()) {
            const accountKey = `${poolKey}\0${account ?? ""}`;
            const meta = accountMeta.get(accountKey);
            if (!meta)
                continue;
            const totals = totalsByAccount.get(accountKey) ?? new Map();
            const anchor = [...totals.keys()].sort((a, b) => (WINDOW_RANK[b] ?? -1) - (WINDOW_RANK[a] ?? -1))[0];
            if (!anchor)
                continue;
            if (poolAnchor === undefined ||
                (WINDOW_RANK[anchor] ?? -1) > (WINDOW_RANK[poolAnchor] ?? -1)) {
                poolAnchor = anchor;
            }
            const price = input.planPriceUsd(meta.providerId, account, meta.family);
            const anchorTotal = totals.get(anchor) ?? 0;
            const factorByWindow = {};
            const windowValuesUsd = {};
            const nominal = NOMINAL_WINDOW_SHARE[anchor] ?? 1;
            for (const [window, total] of totals) {
                if (total <= 0 || anchorTotal <= 0)
                    continue;
                factorByWindow[window] = anchorTotal / total;
                if (price !== undefined && price > 0) {
                    windowValuesUsd[window] = price * nominal * (anchorTotal / total);
                    poolWindowValues[window] = (poolWindowValues[window] ?? 0) + windowValuesUsd[window];
                }
            }
            if (price !== undefined && price > 0) {
                planTotal = (planTotal ?? 0) + price;
                pricedAccounts += 1;
            }
            calibrationByAccount.set(accountKey, {
                providerId: meta.providerId,
                family: meta.family,
                ...(account === undefined ? {} : { account }),
                ...(price !== undefined && price > 0 ? { priceUsd: price } : {}),
                anchor,
                factorByWindow,
                windowValuesUsd,
            });
        }
        if (pricedAccounts < accounts.size)
            planTotal = undefined;
        planPriceByPool.set(poolKey, planTotal);
        windowValuesByPool.set(poolKey, poolWindowValues);
        if (poolAnchor)
            anchorByPool.set(poolKey, poolAnchor);
    }
    const accountIntervals = rawIntervals.flatMap((interval) => {
        const accountKey = `${interval.poolKey}\0${interval.account ?? ""}`;
        const calibration = calibrationByAccount.get(accountKey);
        const factor = calibration?.factorByWindow[interval.window];
        if (!calibration || factor === undefined)
            return [];
        const windowValue = calibration.windowValuesUsd[interval.window];
        return [
            {
                poolKey: interval.poolKey,
                providerId: interval.providerId,
                family: interval.family,
                accountKey,
                window: interval.window,
                fromMs: interval.fromMs,
                toMs: interval.toMs,
                anchorDeltaPercent: interval.deltaPercent * factor,
                ...(windowValue !== undefined
                    ? { subscriptionUsd: (interval.deltaPercent / 100) * windowValue }
                    : {}),
            },
        ];
    });
    // Merge overlapping account spans per pool and window into elementary segments: boundaries
    // are every interval start/end, each segment tallies the pool's messages once, and each
    // covering account contributes its pro-rata share of its interval's burn.
    const mergedList = [];
    const byPoolWindow = new Map();
    for (const interval of accountIntervals) {
        const key = `${interval.poolKey}\0${interval.window}`;
        const list = byPoolWindow.get(key) ?? [];
        list.push(interval);
        byPoolWindow.set(key, list);
    }
    for (const list of byPoolWindow.values()) {
        const boundaries = [...new Set(list.flatMap((i) => [i.fromMs, i.toMs]))].sort((a, b) => a - b);
        for (let index = 1; index < boundaries.length; index += 1) {
            const fromMs = boundaries[index - 1] ?? 0;
            const toMs = boundaries[index] ?? 0;
            if (toMs <= fromMs)
                continue;
            let anchorDeltaSum = 0;
            let subscriptionSum = 0;
            let accounts = 0;
            let allPriced = true;
            for (const interval of list) {
                if (interval.fromMs >= toMs || interval.toMs <= fromMs)
                    continue;
                const overlap = Math.min(interval.toMs, toMs) - Math.max(interval.fromMs, fromMs);
                const span = interval.toMs - interval.fromMs;
                if (overlap <= 0 || span <= 0)
                    continue;
                const fraction = overlap / span;
                accounts += 1;
                anchorDeltaSum += interval.anchorDeltaPercent * fraction;
                if (interval.subscriptionUsd !== undefined) {
                    subscriptionSum += interval.subscriptionUsd * fraction;
                }
                else {
                    allPriced = false;
                }
            }
            if (accounts === 0)
                continue;
            const first = list[0];
            if (!first)
                continue;
            mergedList.push({
                poolKey: first.poolKey,
                providerId: first.providerId,
                family: first.family,
                window: first.window,
                fromMs,
                toMs,
                accounts,
                anchorDeltaPercent: anchorDeltaSum / accounts,
                byModel: new Map(),
                ...(allPriced && subscriptionSum > 0 ? { subscriptionUsd: subscriptionSum } : {}),
            });
        }
    }
    for (const interval of mergedList) {
        interval.byModel = tallyInterval(input.messagesByPool.get(interval.poolKey) ?? [], interval.fromMs, interval.toMs);
    }
    // Clean segments attribute their whole subscription burn to the dominant model, which must
    // dominate both priced dollars and all tokens (an unpriced heavyweight breaks the claim).
    const observationsByPool = new Map();
    const cleanCounts = new Map();
    for (const interval of mergedList) {
        let totalApi = 0;
        let totalTokens = 0;
        let dominant;
        for (const tally of interval.byModel.values()) {
            totalApi += tally.apiUsd;
            totalTokens += tally.tokens;
            if (!dominant ||
                tally.apiUsd > dominant.apiUsd ||
                (tally.apiUsd === dominant.apiUsd && tally.tokens > dominant.tokens)) {
                dominant = tally;
            }
        }
        if (!dominant || totalApi <= 0 || dominant.apiUsd / totalApi < cleanShare)
            continue;
        if (totalTokens <= 0 || dominant.tokens / totalTokens < cleanShare)
            continue;
        if (dominant.apiUsd < MIN_OBSERVATION_API_USD ||
            dominant.tokens < MIN_OBSERVATION_TOKENS ||
            interval.anchorDeltaPercent <= 0) {
            continue;
        }
        cleanCounts.set(interval.poolKey, (cleanCounts.get(interval.poolKey) ?? 0) + 1);
        const observation = {
            modelKey: `${dominant.providerID}\n${dominant.modelID}`,
            providerID: dominant.providerID,
            modelID: dominant.modelID,
            atMs: interval.toMs,
            ...(interval.subscriptionUsd !== undefined && interval.subscriptionUsd > 0
                ? { multiplier: interval.subscriptionUsd / dominant.apiUsd }
                : {}),
            anchorPercentPerApiUsd: interval.anchorDeltaPercent / dominant.apiUsd,
            anchorPercentPerMillionTokens: (interval.anchorDeltaPercent / dominant.tokens) * 1_000_000,
            apiUsd: dominant.apiUsd,
            tokens: dominant.tokens,
        };
        const poolObservations = observationsByPool.get(interval.poolKey) ?? [];
        poolObservations.push(observation);
        observationsByPool.set(interval.poolKey, poolObservations);
    }
    // Model totals come from the anchor window's intervals only, so windows never double-count.
    const totalsByPoolModel = new Map();
    for (const interval of mergedList) {
        if (interval.window !== anchorByPool.get(interval.poolKey))
            continue;
        for (const tally of interval.byModel.values()) {
            const key = `${interval.poolKey}\0${tally.providerID}\n${tally.modelID}`;
            const total = totalsByPoolModel.get(key) ?? { ...tally, apiUsd: 0, tokens: 0 };
            total.apiUsd += tally.apiUsd;
            total.tokens += tally.tokens;
            total.priced ||= tally.priced;
            totalsByPoolModel.set(key, total);
        }
    }
    const pools = [];
    for (const poolKey of [...accountsByPool.keys()].sort()) {
        const anchor = anchorByPool.get(poolKey);
        const observations = (observationsByPool.get(poolKey) ?? []).sort((a, b) => a.atMs - b.atMs);
        const byModel = new Map();
        for (const observation of observations) {
            const list = byModel.get(observation.modelKey) ?? [];
            list.push(observation);
            byModel.set(observation.modelKey, list);
        }
        const rows = [];
        for (const [modelKey, modelObservations] of byModel) {
            const first = modelObservations[0];
            if (!first)
                continue;
            const total = totalsByPoolModel.get(`${poolKey}\0${modelKey}`);
            const weights = modelObservations.map((observation) => observation.apiUsd);
            const multiplierObservations = modelObservations.filter((observation) => observation.multiplier !== undefined);
            const multiplier = multiplierObservations.length > 0
                ? weightedMedian(multiplierObservations.map((observation) => observation.multiplier), multiplierObservations.map((observation) => observation.apiUsd))
                : undefined;
            const change = multiplierObservations.length >= RECENT_OBSERVATIONS + 3
                ? detectChange(multiplierObservations.map((observation) => observation.multiplier), multiplierObservations.map((observation) => observation.atMs), "multiplier")
                : detectChange(modelObservations.map((observation) => observation.anchorPercentPerApiUsd), modelObservations.map((observation) => observation.atMs), "percentPerApiUsd");
            const observedApiUsd = modelObservations.reduce((sum, o) => sum + o.apiUsd, 0);
            const observedTokens = modelObservations.reduce((sum, o) => sum + o.tokens, 0);
            rows.push({
                providerID: first.providerID,
                modelID: first.modelID,
                ...(multiplier !== undefined ? { multiplier } : {}),
                anchorPercentPerApiUsd: weightedMedian(modelObservations.map((observation) => observation.anchorPercentPerApiUsd), weights),
                anchorPercentPerMillionTokens: weightedMedian(modelObservations.map((observation) => observation.anchorPercentPerMillionTokens), weights),
                observations: modelObservations.length,
                apiUsd: total && total.apiUsd > 0 ? total.apiUsd : observedApiUsd,
                tokens: total && total.tokens > 0 ? total.tokens : observedTokens,
                priced: total?.priced ?? true,
                firstSeenMs: first.atMs,
                lastSeenMs: modelObservations[modelObservations.length - 1]?.atMs ?? first.atMs,
                ...(change ? { change } : {}),
            });
        }
        // Baseline: the model with the most clean observations (ties: most API dollars).
        const baseline = [...rows].sort((a, b) => b.observations - a.observations || b.apiUsd - a.apiUsd)[0];
        const baselineValue = baseline?.multiplier ?? baseline?.anchorPercentPerApiUsd;
        if (baseline && baselineValue !== undefined && baselineValue > 0) {
            for (const row of rows) {
                const value = row.multiplier ?? row.anchorPercentPerApiUsd;
                if (value !== undefined)
                    row.relativeMultiplier = value / baselineValue;
            }
        }
        rows.sort((a, b) => {
            const aValue = a.multiplier ?? a.anchorPercentPerApiUsd ?? Number.POSITIVE_INFINITY;
            const bValue = b.multiplier ?? b.anchorPercentPerApiUsd ?? Number.POSITIVE_INFINITY;
            return aValue - bValue || b.observations - a.observations;
        });
        // Residual over the anchor segments: subscription dollars no model's median explains.
        const anchorIntervals = mergedList.filter((interval) => interval.poolKey === poolKey && interval.window === anchor && interval.subscriptionUsd);
        let unattributedShare;
        if (anchorIntervals.length > 0) {
            const medians = new Map(rows.map((row) => [`${row.providerID}\n${row.modelID}`, row.multiplier]));
            const baselineMultiplier = baseline?.multiplier;
            let consumed = 0;
            let explained = 0;
            for (const interval of anchorIntervals) {
                consumed += interval.subscriptionUsd ?? 0;
                for (const tally of interval.byModel.values()) {
                    const own = medians.get(`${tally.providerID}\n${tally.modelID}`);
                    const multiplier = own ?? baselineMultiplier;
                    if (multiplier !== undefined)
                        explained += multiplier * tally.apiUsd;
                }
            }
            if (consumed > 0) {
                unattributedShare = Math.min(1, Math.max(0, 1 - explained / consumed));
            }
        }
        const providerId = poolKey.includes("/") ? poolKey.slice(0, poolKey.indexOf("/")) : poolKey;
        const family = poolKey.includes("/") ? poolKey.slice(poolKey.indexOf("/") + 1) : "";
        const planPriceUsd = planPriceByPool.get(poolKey);
        pools.push({
            key: poolKey,
            providerId,
            family,
            label: family ? `${providerId} · ${family}` : providerId,
            ...(planPriceUsd !== undefined ? { planPriceUsd } : {}),
            ...(anchor ? { anchorWindow: anchor } : {}),
            windowValuesUsd: windowValuesByPool.get(poolKey) ?? {},
            anchorEstimated: anchor !== undefined && anchor !== "month",
            models: rows,
            ...(unattributedShare !== undefined ? { unattributedShare } : {}),
            intervals: mergedList.filter((interval) => interval.poolKey === poolKey).length,
            cleanIntervals: cleanCounts.get(poolKey) ?? 0,
        });
    }
    if (pools.some((pool) => pool.anchorEstimated)) {
        notes.push("Pools without a monthly window anchor on their longest window; their dollar values are nominal estimates.");
    }
    if (pools.some((pool) => pool.planPriceUsd === undefined)) {
        notes.push("Some pools have no plan price on file, so they show percent-per-dollar rates instead of dollar multipliers. Add allowance-plans.json beside the quota state to set one.");
    }
    const times = input.readings.map((reading) => reading.t);
    return {
        generatedAtMs: input.nowMs,
        ...(times.length > 0 ? { fromMs: Math.min(...times), toMs: Math.max(...times) } : {}),
        pools,
        notes,
    };
}
//# sourceMappingURL=allowance.js.map