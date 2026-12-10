"use strict";
/**
 * Fixture harness for init.js: stubs the Rune host (@opencode/plugin,
 * @opencode/ui, and the Process/Server/Store/Layout services) and feeds
 * fixture RPC + CLI payloads shaped like the real vendored plugin's
 * (dist/rpc.js QuotaRpc, dist/core/types.d.ts QuotaSnapshot,
 * dist/lib/quota-export.js export v3).
 *
 * Run: node tests/fixture-harness.js
 */
const assert = require("assert");
const Module = require("module");
const path = require("path");

const INIT_PATH = path.join(__dirname, "..", "init.js");
const NOW = 1800000000000;
const NOW_S = Math.floor(NOW / 1000);

function makeUi() {
    return {
        text: (content, props) => ({ kind: "text", content: String(content), props: props || {} }),
        row: (props, children) => ({ kind: "row", props, children }),
        col: (props, children) => ({ kind: "col", props, children }),
        button: (props) => ({ kind: "button", props }),
        metric: (props) => ({ kind: "metric", props }),
        progressCircle: (props) => ({ kind: "progressCircle", props }),
    };
}

function collectText(node, out) {
    if (!node || typeof node !== "object") return out;
    if (node.kind === "text") out.push(node.content);
    if (node.kind === "button" && node.props) out.push(String(node.props.text || ""));
    if (node.kind === "metric" && node.props) out.push(String(node.props.text || ""));
    (node.children || []).forEach((c) => collectText(c, out));
    return out;
}

function findButton(node) {
    if (!node || typeof node !== "object") return null;
    if (node.kind === "button") return node;
    for (const c of node.children || []) {
        const found = findButton(c);
        if (found) return found;
    }
    return null;
}

function findButtons(node, out) {
    out = out || [];
    if (!node || typeof node !== "object") return out;
    if (node.kind === "button") out.push(node);
    (node.children || []).forEach((c) => findButtons(c, out));
    return out;
}

function findButtonByText(node, text) {
    return findButtons(node).find((b) => String((b.props && b.props.text) || "").indexOf(text) >= 0) || null;
}

async function flush() {
    for (let i = 0; i < 40; i++) await new Promise((r) => setImmediate(r));
}

function defaultRunProcess(spec, state, setup) {
    const args = spec.args || [];
    if (args.indexOf("show") >= 0) {
        state.cliShowCalls.push(spec);
        return Promise.resolve(setup.cliResult || { ok: true, stdout: "", stderr: "" });
    }
    // Bun resolution probes.
    return Promise.resolve({ ok: true, stdout: "", stderr: "" });
}

async function scenario(name, setup, fn) {
    const state = {
        now: setup.now || NOW,
        stored: setup.stored || "",
        rpcCalls: [],
        processCalls: [],
        cliShowCalls: [],
        panel: null,
        pill: null,
        titlebar: null,
        window: null,
        windowsOpened: [],
        commands: {},
        events: {},
    };
    const realNow = Date.now;
    const originalLoad = Module._load;
    let windowSetup = null;

    Date.now = () => state.now;
    Module._load = function (request, ...rest) {
        if (request === "@opencode/plugin") {
            return { defineWindow: (f) => { windowSetup = f; return {}; } };
        }
        if (request === "@opencode/ui") return makeUi();
        return originalLoad.call(this, request, ...rest);
    };

    const Process = {
        RunAsync: (spec) => {
            state.processCalls.push(spec);
            return setup.runProcess ? setup.runProcess(spec, state) : defaultRunProcess(spec, state, setup);
        },
    };
    const Server = {
        OnEvent: (prefix) => ({
            Connect: (cb) => { state.events[prefix] = cb; return { dispose() {} }; },
        }),
    };
    if (setup.rpcAsync) {
        Server.RpcAsync = (id, method, input, opts) => {
            state.rpcCalls.push({ id, method, input, opts });
            return setup.rpcAsync(id, method, input, opts, state);
        };
    }
    const snapStore = setup.makeStore ? setup.makeStore(state) : {
        Get: () => state.stored,
        Set: (v) => { state.stored = v; },
    };
    const StoreService = setup.storeThrows
        ? { Value: () => { throw new Error("store unavailable"); } }
        : { Value: () => snapStore };
    const ctx = {
        GetService: (name) => ({
            Process,
            Layout: { TogglePanel: () => {} },
            Server,
            Store: StoreService,
            Sessions: setup.makeSessions ? setup.makeSessions(state) : undefined,
            Windows: setup.makeWindows ? setup.makeWindows(state) : undefined,
        }[name]),
        CreateSignal: () => {
            let version = 0;
            return { Fire: () => { version += 1; }, Version: () => version };
        },
        AddPanel: (s) => { state.panel = s; },
        AddComposerPill: (s) => { state.pill = s; },
        AddTitlebarItem: (s) => { state.titlebar = s; },
        AddWindow: (s) => { state.window = s; },
        AddCommand: (s) => { state.commands[s.id] = s; },
    };
    const view = { Memo: (key, ver, f) => f(), Handler: (f) => f };
    const api = {
        state,
        renderPanelTree: () => state.panel.render(view, { directory: "/work/proj", sessionId: "s1" }),
        panelText: () => collectText(state.panel.render(view, { directory: "/work/proj", sessionId: "s1" }), []).join("\n"),
        pressButton: async () => {
            const tree = state.panel.render(view, { directory: "/work/proj", sessionId: "s1" });
            const btn = findButtonByText(tree, "Refresh from providers") || findButtonByText(tree, "Reload cache") || findButton(tree);
            assert(btn, "refresh button rendered");
            btn.props.onPress();
            await flush();
        },
        pressButtonByText: async (text) => {
            const tree = state.panel.render(view, { directory: "/work/proj", sessionId: "s1" });
            const btn = findButtonByText(tree, text);
            assert(btn, "button rendered: " + text);
            btn.props.onPress();
            await flush();
            return btn;
        },
        pillShow: () => state.pill.show({ directory: "/work/proj", sessionId: "s1" }),
    };

    try {
        delete require.cache[INIT_PATH];
        require(INIT_PATH);
        assert(windowSetup, "defineWindow captured");
        windowSetup(ctx);
        await flush();
        await fn(api);
        console.log("ok - " + name);
    } finally {
        Module._load = originalLoad;
        Date.now = realNow;
        delete require.cache[INIT_PATH];
    }
}

// ---- fixtures, shaped after the vendored plugin's real outputs ----------------

function rpcSnapshot({ revision = 1, pctA = 42, okAtMs = NOW - 5 * 60000 } = {}) {
    return {
        version: 6,
        providers: [
            {
                providerId: "anthropic", label: "Anthropic", okAtMs, checkedAtMs: okAtMs, refreshing: false,
                rows: [{
                    id: "anthropic.weekly", providerId: "anthropic", label: "Weekly", type: "quota",
                    method: "remote_api", authority: "provider_reported", window: "week", prominence: "primary",
                    percentRemaining: pctA, resetsAt: new Date(NOW + 3 * 86400000).toISOString(),
                }],
            },
            {
                providerId: "opencode-go", label: "OpenCode Go", okAtMs: NOW - 9 * 60000, checkedAtMs: NOW - 60000,
                error: { code: "rate_limited", detail: "slow down" }, refreshing: false,
                rows: [{
                    id: "opencode-go.monthly", providerId: "opencode-go", label: "Monthly", type: "quota",
                    method: "remote_api", authority: "provider_reported", window: "month", prominence: "primary",
                    percentRemaining: 7,
                }],
            },
            {
                providerId: "copilot", label: "Copilot", okAtMs: NOW - 2 * 60000, refreshing: false,
                rows: [{
                    id: "copilot.balance", providerId: "copilot", label: "Balance", type: "balance",
                    method: "remote_api", authority: "provider_reported", prominence: "primary",
                    amount: { decimal: "12.5", unit: { kind: "currency", code: "USD" } },
                }],
            },
            {
                providerId: "kimi", label: "Kimi", checkedAtMs: NOW - 60000, refreshing: false,
                error: { code: "network" }, rows: [],
            },
            {
                providerId: "xai", label: "xAI", refreshing: true, rows: [],
            },
        ],
        resetNotices: [],
        generatedAtMs: NOW,
        serverId: "server-1",
        revision,
    };
}

function cliExport({ fetchedAgoS = 3600, exportedAgoS = 10 } = {}) {
    return JSON.stringify({
        version: 3,
        exportedAt: NOW_S - exportedAgoS,
        fromCache: true,
        cacheAgeSeconds: fetchedAgoS,
        providers: {
            anthropic: {
                status: "partial",
                fetchedAt: NOW_S - fetchedAgoS,
                entries: [{
                    id: "anthropic.weekly", name: "Anthropic Weekly", resultType: "quota",
                    acquisitionMethod: "remote_api", ownership: "maintained", authority: "provider_reported",
                    window: "Weekly", renderType: "percent", percentRemaining: 15, resetAt: NOW_S + 86400,
                }],
                errors: [{ label: "Anthropic", message: "one login failed" }],
            },
            kimi: { status: "error", fetchedAt: NOW_S - fetchedAgoS, error: "Kimi: network down" },
        },
    });
}

async function main() {
    // A: RPC works — snapshot on open, genuine manual refresh, partial and
    // value rows preserved, freshness from okAtMs, no CLI spawn.
    await scenario("rpc snapshot + manual refresh", {
        rpcAsync: (id, method, input) => {
            if (method === "snapshot") return Promise.resolve({ ok: true, status: 200, json: { output: { snapshot: rpcSnapshot({}) } } });
            if (method === "refresh") return Promise.resolve({ ok: true, status: 200, json: { output: { snapshot: rpcSnapshot({ revision: 2, pctA: 40 }) } } });
            return Promise.resolve({ ok: false, status: 404, json: {} });
        },
    }, async (api) => {
        const { state } = api;
        assert.strictEqual(state.rpcCalls[0].id, "slkiser.opencode-quota");
        assert.strictEqual(state.rpcCalls[0].method, "snapshot");
        assert.strictEqual(state.cliShowCalls.length, 0, "RPC path must not spawn the CLI");

        let text = api.panelText();
        assert(text.indexOf("Provider data fetched 2 min ago · oldest 9 min ago") >= 0, "header shows provider fetch ages (newest Copilot 2m, oldest partial Go 9m):\n" + text);
        assert(text.indexOf("From the server plugin") >= 0, "source line names server plugin");
        assert(text.indexOf("42% left") >= 0, "ok provider row shown");
        assert(text.indexOf("7% left") >= 0, "partial provider row preserved:\n" + text);
        assert(text.indexOf("partial") >= 0 && text.indexOf("rate_limited") >= 0, "partial error shown");
        assert(text.indexOf("12.5 USD left") >= 0, "value row preserved:\n" + text);
        assert(text.indexOf("Kimi: network") >= 0, "error-only provider shown");
        assert(text.indexOf("xAI: checking") >= 0, "refreshing provider shown");
        assert(text.indexOf("Refresh from providers") >= 0, "honest refresh label");

        const pill = api.pillShow();
        assert.strictEqual(pill.label, "Quota 7% left");
        assert(pill.title.indexOf("fetched 9 min ago") >= 0, "pill title carries fetched age: " + pill.title);

        await api.pressButton();
        const refresh = state.rpcCalls.find((c) => c.method === "refresh");
        assert(refresh, "manual press calls RPC refresh");
        assert.deepStrictEqual(refresh.input, { reason: "manual" });
        assert.strictEqual(refresh.opts.timeout, 120);
        text = api.panelText();
        assert(text.indexOf("40% left") >= 0, "manual refresh updated rows:\n" + text);
        assert.strictEqual(state.cliShowCalls.length, 0);
        assert.strictEqual(state.commands.refresh.title, "Quota: Refresh from providers");
    });

    // B: RPC unavailable — falls back to the cache-only CLI reload, labelled
    // as such, with the real (old) fetched age even though the export was
    // regenerated just now. Partial rows survive. Leading log noise in
    // stdout must not break JSON parsing.
    await scenario("rpc unavailable falls back to labelled cache reload", {
        rpcAsync: () => Promise.resolve({
            ok: false, status: 503,
            json: { type: "rpc.unavailable", message: "RPC is unavailable: slkiser.opencode-quota" },
        }),
        cliResult: { ok: true, stdout: "ExperimentalWarning: something\n" + cliExport({}), stderr: "" },
    }, async (api) => {
        const { state } = api;
        let text = api.panelText();
        assert(text.indexOf("15% left") >= 0, "partial CLI rows preserved:\n" + text);
        assert(text.indexOf("Provider data fetched 1 h ago") >= 0, "header shows export fetchedAt age, not reloaded/exported time:\n" + text);
        assert(text.indexOf("Cached snapshot from disk (not a provider check)") >= 0, "cache source labelled");
        assert(text.indexOf("Reload cache") >= 0, "button honestly labelled Reload cache");
        assert(text.indexOf("rpc.unavailable") >= 0, "RPC failure reason shown:\n" + text);
        assert(text.indexOf("kimi: Kimi: network down") >= 0, "CLI error provider shown:\n" + text);
        assert.strictEqual(state.cliShowCalls.length, 1);

        await api.pressButton();
        assert.strictEqual(state.rpcCalls.filter((c) => c.method === "refresh").length, 1, "manual press retries RPC");
        assert.strictEqual(state.cliShowCalls.length, 2, "manual press falls back to one more cache reload");
        text = api.panelText();
        assert(text.indexOf("Reload cache") >= 0);
    });

    // B2: a transient RPC failure must not stick. Automatic loads retry
    // the primary RPC once the 60 s automatic interval has elapsed (no
    // manual press or event needed): inside the cooldown nothing is
    // retried; after it, the automatic snapshot succeeds, clears the
    // failure label, and no extra CLI spawn happens.
    await scenario("rpc failure does not suppress automatic retry after cooldown", {
        rpcAsync: (id, method, input, opts, state) => {
            if (state.rpcCalls.length === 1) {
                return Promise.resolve({ ok: false, status: 503, json: { type: "rpc.unavailable", message: "RPC is unavailable: slkiser.opencode-quota" } });
            }
            return Promise.resolve({ ok: true, status: 200, json: { output: { snapshot: rpcSnapshot({ revision: 1, pctA: 33 }) } } });
        },
        cliResult: { ok: true, stdout: cliExport({}), stderr: "" },
    }, async (api) => {
        const { state } = api;
        let text = api.panelText();
        assert(text.indexOf("15% left") >= 0, "initial failure falls back to cache:\n" + text);
        assert(text.indexOf("Reload cache") >= 0, "button labelled cache after RPC failure");
        assert.strictEqual(state.rpcCalls.filter((c) => c.method === "snapshot").length, 1);
        assert.strictEqual(state.cliShowCalls.length, 1);

        state.now += 30000;
        api.panelText();
        await flush();
        assert.strictEqual(state.rpcCalls.length, 1, "no RPC retry inside the automatic cooldown");
        assert.strictEqual(state.cliShowCalls.length, 1, "no CLI reload inside the automatic cooldown");

        state.now += 31000; // 61 s after the failed attempt
        api.panelText();
        await flush();
        assert.strictEqual(state.rpcCalls.filter((c) => c.method === "snapshot").length, 2, "automatic load retries RPC after cooldown");
        assert.strictEqual(state.cliShowCalls.length, 1, "successful RPC retry needs no CLI fallback");
        text = api.panelText();
        assert(text.indexOf("33% left") >= 0, "recovered RPC rows shown:\n" + text);
        assert(text.indexOf("From the server plugin") >= 0, "source switches back to server plugin");
        assert(text.indexOf("Refresh from providers") >= 0, "failure label cleared after RPC recovery");
        assert(text.indexOf("rpc.unavailable") < 0, "stale RPC error cleared");
    });

    // C: no RpcAsync (older host) + failing CLI — no retry loop from
    // renders/pill/turn events; one automatic retry after the throttle,
    // manual press always allowed.
    await scenario("no rpc + failing cli: throttled, no retry loop", {
        cliResult: { ok: false, stdout: "", stderr: "boom" },
    }, async (api) => {
        const { state } = api;
        assert.strictEqual(state.commands.refresh.title, "Quota: Reload cache");
        assert.strictEqual(state.cliShowCalls.length, 1, "initial load attempted once");

        for (let i = 0; i < 5; i++) api.panelText();
        for (let i = 0; i < 5; i++) api.pillShow();
        state.events["session.execution.succeeded"]();
        await flush();
        assert.strictEqual(state.cliShowCalls.length, 1, "renders/turns must not retrigger loads: " + state.cliShowCalls.length);

        state.now += 61000;
        api.panelText();
        await flush();
        assert.strictEqual(state.cliShowCalls.length, 2, "one automatic retry after throttle");

        await api.pressButton();
        assert.strictEqual(state.cliShowCalls.length, 3, "manual press bypasses throttle");
        const text = api.panelText();
        assert(text.indexOf("No quota snapshot yet.") >= 0, "failure shown honestly:\n" + text);
        assert(text.indexOf("Reload cache") >= 0);
    });

    // D: legacy stored snapshot { at, data } — renders from cache with the
    // providers' real fetched age (2 h), not the recent re-read time (10 s),
    // and does not spawn a load inside the throttle window.
    await scenario("legacy stored snapshot shows real fetched age", {
        stored: JSON.stringify({ at: NOW - 10000, data: JSON.parse(cliExport({ fetchedAgoS: 7200, exportedAgoS: 10 })) }),
        cliResult: { ok: true, stdout: cliExport({}), stderr: "" },
    }, async (api) => {
        const text = api.panelText();
        assert(text.indexOf("55% left") < 0, "fixture percent is 15");
        assert(text.indexOf("15% left") >= 0, "legacy rows render:\n" + text);
        assert(text.indexOf("Provider data fetched 2 h ago") >= 0, "fetched age from export fetchedAt:\n" + text);
        assert(text.indexOf("Provider data fetched just now") < 0, "must not claim the re-read as fetched");
        assert(text.indexOf("Cached snapshot from disk (not a provider check)") >= 0);
        assert.strictEqual(api.state.cliShowCalls.length, 0, "stored snapshot inside throttle: no spawn");
    });

    // E: pushed `changed` events — newer revision updates, stale/duplicate
    // revisions are ignored, and accepting an event does not trigger a
    // snapshot call storm on re-render.
    await scenario("rpc changed events dedupe by revision", {
        rpcAsync: (id, method) => {
            if (method === "snapshot") return Promise.resolve({ ok: true, status: 200, json: { snapshot: rpcSnapshot({ revision: 1 }) } });
            return Promise.resolve({ ok: false, status: 500, json: {} });
        },
    }, async (api) => {
        const { state } = api;
        assert(api.panelText().indexOf("42% left") >= 0);
        const snapshotCalls = state.rpcCalls.filter((c) => c.method === "snapshot").length;

        const changed = state.events["rpc.slkiser.opencode-quota.changed"];
        assert(changed, "changed event subscribed");
        changed({ type: "rpc.slkiser.opencode-quota.changed", directory: "/work/proj", data: { snapshot: rpcSnapshot({ revision: 2, pctA: 60 }) } });
        changed({ type: "rpc.slkiser.opencode-quota.changed", directory: "/work/proj", data: { snapshot: rpcSnapshot({ revision: 2, pctA: 61 }) } });
        changed({ type: "rpc.slkiser.opencode-quota.changed", directory: "/work/proj", data: { data: { snapshot: rpcSnapshot({ revision: 1, pctA: 99 }) } } });
        changed({ type: "rpc.slkiser.opencode-quota.changed", directory: "/other", data: { snapshot: rpcSnapshot({ revision: 3, pctA: 1 }) } });
        await flush();

        const text = api.panelText();
        assert(text.indexOf("60% left") >= 0, "newer event revision applied:\n" + text);
        assert(text.indexOf("61% left") < 0 && text.indexOf("99% left") < 0 && text.indexOf("1% left") < 0, "stale/foreign events ignored");
        assert.strictEqual(state.rpcCalls.filter((c) => c.method === "snapshot").length, snapshotCalls, "event accept must not retrigger snapshot loads");
    });

    // F: Store.Value throws (differing/absent Store contract) — setup must
    // not hang or fail; the panel still renders from RPC with the
    // in-memory fallback cache.
    await scenario("store unavailable: setup continues with in-memory cache", {
        storeThrows: true,
        rpcAsync: () => Promise.resolve({ ok: true, status: 200, json: { output: { snapshot: rpcSnapshot({}) } } }),
    }, async (api) => {
        const text = api.panelText();
        assert(text.indexOf("42% left") >= 0, "renders despite Store failure:\n" + text);
        assert(text.indexOf("From the server plugin") >= 0);
    });

    // G: Store value without Get/Set (wrong shape), and a Get() that
    // returns an already-parsed object instead of a JSON string — both
    // must leave setup/rendering working.
    await scenario("store wrong shape: setup continues", {
        makeStore: () => ({}),
        rpcAsync: () => Promise.resolve({ ok: true, status: 200, json: { output: { snapshot: rpcSnapshot({}) } } }),
    }, async (api) => {
        const text = api.panelText();
        assert(text.indexOf("42% left") >= 0, "renders despite shapeless Store:\n" + text);
    });

    await scenario("store Get returns object: legacy snapshot renders", {
        makeStore: () => ({
            Get: () => ({ at: NOW - 10000, data: JSON.parse(cliExport({ fetchedAgoS: 7200, exportedAgoS: 10 })) }),
            Set: () => {},
        }),
    }, async (api) => {
        const text = api.panelText();
        assert(text.indexOf("15% left") >= 0, "object-valued legacy snapshot renders:\n" + text);
        assert(text.indexOf("Provider data fetched 2 h ago") >= 0, "real fetched age shown:\n" + text);
        assert.strictEqual(api.state.cliShowCalls.length, 0, "no load inside throttle window");
    });

    // H: folded summary shows one picked (lowest) row per provider, and the
    // usage-window button opens the auxiliary window when the host provides
    // AddWindow + the Windows service.
    await scenario("folded summary picks one row per provider; usage window opens", {
        rpcAsync: (id, method) => {
            if (method === "snapshot") {
                const snap = rpcSnapshot({});
                snap.providers[0].rows.push({
                    id: "anthropic.hourly", providerId: "anthropic", label: "Hourly", type: "quota",
                    method: "remote_api", authority: "provider_reported", window: "hour", prominence: "secondary",
                    percentRemaining: 80, resetsAt: new Date(NOW + 3600000).toISOString(),
                });
                return Promise.resolve({ ok: true, status: 200, json: { output: { snapshot: snap } } });
            }
            return Promise.resolve({ ok: false, status: 404, json: {} });
        },
        makeWindows: (state) => ({ Open: (id) => state.windowsOpened.push(id) }),
    }, async (api) => {
        const { state } = api;
        assert(state.window && state.window.id === "usage", "usage window contributed");
        let text = api.panelText();
        assert(text.indexOf("42% left") >= 0 && text.indexOf("80% left") >= 0, "full view shows every row:\n" + text);
        assert(text.indexOf("resets in 3 d") >= 0, "precise relative reset shown:\n" + text);
        await api.pressButtonByText("Summary only");
        text = api.panelText();
        assert(text.indexOf("Show all") >= 0, "fold toggle flips label");
        assert(text.indexOf("42% left") >= 0, "folded keeps picked (lowest) anthropic row:\n" + text);
        assert(text.indexOf("80% left") < 0, "folded hides the unpicked anthropic row:\n" + text);
        await api.pressButtonByText("Show all");
        text = api.panelText();
        assert(text.indexOf("80% left") >= 0, "expanding restores every row:\n" + text);
        await api.pressButtonByText("Open usage window");
        assert.deepStrictEqual(state.windowsOpened, ["usage"], "usage button opens the window");
    });

    // I: with a Sessions service, the composer pill follows the model the
    // session runs with (falling back to the global lowest otherwise, as in
    // scenario A), and the titlebar pill summarises the first providers.
    await scenario("pill follows the session model via Sessions; titlebar summarises", {
        rpcAsync: (id, method) => {
            if (method === "snapshot") return Promise.resolve({ ok: true, status: 200, json: { output: { snapshot: rpcSnapshot({}) } } });
            return Promise.resolve({ ok: false, status: 404, json: {} });
        },
        makeSessions: () => ({ Get: (sessionId) => sessionId === "s1" ? { id: "s1", providerId: "anthropic", modelId: "claude-test" } : null }),
    }, async (api) => {
        const { state } = api;
        const pill = api.pillShow();
        assert.strictEqual(pill.label, "Quota 42% left", "pill shows the current model's provider, not the global lowest (7%)");
        assert.strictEqual(pill.tone, undefined, "no tone at 42%");
        assert(state.titlebar, "titlebar item contributed");
        const tb = state.titlebar.show();
        assert(tb.label.indexOf("Anthropic 42%") >= 0, "titlebar names first provider: " + tb.label);
        assert(tb.label.indexOf("OpenCode Go 7%") >= 0, "titlebar names second provider: " + tb.label);
    });
}

main().then(() => {
    console.log("fixture harness: all scenarios passed");
}).catch((err) => {
    console.error(err && err.stack || err);
    process.exitCode = 1;
});
