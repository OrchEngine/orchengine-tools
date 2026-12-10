// OpenCode Quota for Rune: side panel + composer pill over the vendored
// @slkiser/opencode-quota server plugin.
//
// Primary data path: the server plugin RPC (`Server.RpcAsync`, contract 1.15+)
// — `snapshot` for the last known rows, `refresh` with reason "manual" for a
// genuine provider check, and the RPC `changed` event for pushed snapshots.
// Fallback (older host without RpcAsync, or the server plugin not loaded for
// this folder): the vendored CLI `show --json`, which only reads the last
// known snapshot file. That path is labelled "Reload cache" everywhere and
// never presented as a provider refresh.
//
// Freshness shown is the providers' own fetch time (RPC `okAtMs`, CLI export
// `fetchedAt`), never the time this plugin re-read a snapshot.
const plugin = require("@opencode/plugin");
const ui = require("@opencode/ui");

const PLUGIN_BIN = "/home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-quota/dist/bin/opencode-quota.js";
const RPC_ID = "slkiser.opencode-quota";
// Automatic (non-manual) loads at most once a minute. Manual presses always
// load (single-flight). This also breaks the retry loop where a failed load
// re-renders, re-renders call load again, and the CLI is spawned forever.
const AUTO_MIN_MS = 60000;
const RPC_SNAPSHOT_TIMEOUT_S = 30;
const RPC_REFRESH_TIMEOUT_S = 120;
const WINDOW_LABELS = {
    rpm: "RPM", hour: "Hourly", five_hour: "5h", session: "Session", day: "Daily",
    week: "Weekly", month: "Monthly", year: "Yearly", mcp: "MCP", code_review: "Code Review",
};

module.exports = plugin.defineWindow((ctx) => {
    const Process = ctx.GetService("Process");
    const Layout = ctx.GetService("Layout");
    const Server = ctx.GetService("Server");
    const changed = ctx.CreateSignal();
    const foldSignal = ctx.CreateSignal();
    let folded = false;

    // Optional contract 1.15 surfaces: Sessions (current-model pill pick and
    // the session usage footer) and Windows (the auxiliary usage window).
    // Older hosts and the fixture harness may not provide them; every use
    // below is guarded so absence degrades to the lowest-quota behaviour.
    function safeService(name) {
        try {
            const svc = ctx.GetService(name);
            return svc && typeof svc === "object" ? svc : null;
        } catch (e) { return null; }
    }
    const Sessions = safeService("Sessions");
    const Windows = safeService("Windows");

    function panelVersion() {
        return changed.Version() + ":" + foldSignal.Version();
    }

    // The Store is only a cache, so never let a differing/absent Store
    // contract block setup or rendering: fall back to an in-memory value.
    // The documented contract is synchronous Get()/Set() with the value in
    // memory before setup; a non-string Get() result (e.g. an already-parsed
    // object) is accepted as-is, and anything unusable is simply ignored.
    let memoryStored = "";
    let snapStore = null;
    try {
        let Store = null;
        try { Store = ctx.GetService("Store"); } catch (e) { Store = null; }
        const store = Store && typeof Store.Value === "function" ? Store.Value("snapshot", "") : null;
        if (store && typeof store.Get === "function" && typeof store.Set === "function") snapStore = store;
    } catch (e) { snapStore = null; }
    if (!snapStore) {
        snapStore = {
            Get: () => memoryStored,
            Set: (v) => { memoryStored = v; },
        };
    }

    let rpcCapable = false;
    try { rpcCapable = !!(Server && typeof Server.RpcAsync === "function"); } catch (e) { rpcCapable = false; }

    // Stored snapshot, v2: { v:2, source:"rpc"|"cli", reloadedAtMs, snapshot?, data? }
    // `snapshot` is the trimmed RPC QuotaSnapshot; `data` is the CLI export.
    // A legacy v1 value { at, data } loads as a CLI snapshot reloaded at `at`.
    let snap = null;
    try {
        const stored = snapStore.Get();
        const raw = typeof stored === "string" ? (stored ? JSON.parse(stored) : null) : stored;
        if (raw && raw.v === 2 && (raw.snapshot || raw.data)) {
            snap = raw;
        } else if (raw && raw.data && raw.data.providers && typeof raw.data.providers === "object" && !Array.isArray(raw.data.providers)) {
            snap = { v: 2, source: "cli", reloadedAtMs: isFiniteNumber(raw.at) ? raw.at : 0, data: raw.data };
        }
    } catch (e) { snap = null; }

    let fetching = false;
    let fetchKind = null; // "rpc-refresh" | "rpc-snapshot" | "cli"
    let lastAttemptMs = snap && isFiniteNumber(snap.reloadedAtMs) ? snap.reloadedAtMs : 0;
    let lastError = null;
    let rpcFailed = false;
    let bunPath = null;
    let knownDirectory = "";

    function isFiniteNumber(v) { return typeof v === "number" && Number.isFinite(v); }

    function noteDirectory(d) {
        if (typeof d === "string" && d) knownDirectory = d;
    }

    function resolveBun() {
        if (bunPath) return Promise.resolve(bunPath);
        return Process.RunAsync({
            program: "sh",
            args: ["-c", "ls $HOME/.local/share/mise/installs/node/*/bin/bun 2>/dev/null | sort -V | tail -n 1"],
            timeout: 10,
        }).then((lsOut) => {
            const candidates = [];
            const fromLs = (lsOut.stdout || "").trim();
            if (fromLs) candidates.push(fromLs);
            candidates.push("bun");
            candidates.push("/home/mororo250/.local/share/mise/installs/node/26.13.1/bin/bun");
            let chain = Promise.resolve(null);
            candidates.forEach((cand) => {
                chain = chain.then((found) => {
                    if (found) return found;
                    return Process.RunAsync({ program: cand, args: ["--version"], timeout: 10 })
                        .then((v) => (v.ok ? cand : null))
                        .catch(() => null);
                });
            });
            return chain;
        }).then((found) => {
            bunPath = found || "bun";
            return bunPath;
        }).catch(() => {
            bunPath = "bun";
            return bunPath;
        });
    }

    // ---- negotiation helpers for the RPC envelope -------------------------------
    // The server answers POST /api/rpc/<id>/<method> with { output: <method
    // output> } and the method output here is { snapshot }. Hosts may hand
    // RpcAsync callers that body, the unwrapped output, or the snapshot
    // itself, so unwrap defensively and then validate the provider list.

    function snapshotFromPayload(payload) {
        let v = payload;
        for (let i = 0; i < 4 && v && typeof v === "object"; i++) {
            if (Array.isArray(v.providers)) return v;
            if (v.snapshot && typeof v.snapshot === "object") { v = v.snapshot; continue; }
            if (v.output && typeof v.output === "object") { v = v.output; continue; }
            if (v.data && typeof v.data === "object") { v = v.data; continue; }
            break;
        }
        return v && Array.isArray(v.providers) ? v : null;
    }

    function snapshotFromResponse(resp) {
        if (!resp) return null;
        let json = resp.json;
        if ((json === undefined || json === null) && typeof resp.text === "string" && resp.text) {
            try { json = JSON.parse(resp.text); } catch (e) { json = null; }
        }
        return snapshotFromPayload(json);
    }

    function rpcErrorReason(resp, method) {
        let msg = "";
        const j = resp && resp.json;
        if (j && typeof j === "object") {
            msg = j.message || j.error || "";
            if (j.type && msg) msg = j.type + ": " + msg;
            else if (j.type) msg = j.type;
        }
        if (!msg && resp) msg = resp.error || "";
        if (!msg && resp && typeof resp.text === "string" && resp.text) msg = resp.text.slice(0, 160);
        if (!msg && resp) msg = "status " + resp.status;
        return "Server plugin RPC " + method + " unavailable" + (msg ? ": " + msg : "");
    }

    function errorText(err) {
        if (!err) return "unknown error";
        const m = err.message || err.type || String(err);
        return typeof m === "string" && m ? m.slice(0, 160) : "unknown error";
    }

    // Keep only what the panel renders; the RPC snapshot also carries the
    // server settings and words, which this plugin does not need.
    function trimRpcSnapshot(s) {
        const providers = [];
        (Array.isArray(s.providers) ? s.providers : []).forEach((p) => {
            if (!p || typeof p !== "object") return;
            const prov = {
                providerId: typeof p.providerId === "string" ? p.providerId : "",
                label: typeof p.label === "string" && p.label ? p.label : (p.providerId || ""),
                rows: Array.isArray(p.rows) ? p.rows : [],
                refreshing: !!p.refreshing,
            };
            if (isFiniteNumber(p.okAtMs)) prov.okAtMs = p.okAtMs;
            if (isFiniteNumber(p.checkedAtMs)) prov.checkedAtMs = p.checkedAtMs;
            if (p.error && typeof p.error === "object") prov.error = p.error;
            providers.push(prov);
        });
        return {
            version: 6,
            providers: providers,
            generatedAtMs: isFiniteNumber(s.generatedAtMs) ? s.generatedAtMs : 0,
            serverId: typeof s.serverId === "string" ? s.serverId : "",
            revision: isFiniteNumber(s.revision) ? s.revision : 0,
        };
    }

    function persistSnap() {
        try { snapStore.Set(JSON.stringify(snap)); } catch (e) { /* in-memory copy still renders */ }
    }

    // Accept an RPC snapshot unless it is a stale revision of the same server.
    // Returns true when the displayed snapshot changed.
    function acceptRpcSnapshot(raw) {
        const clean = trimRpcSnapshot(raw);
        if (snap && snap.source === "rpc" && snap.snapshot && clean.revision && snap.snapshot.revision) {
            const sameServer = !clean.serverId || !snap.snapshot.serverId || clean.serverId === snap.snapshot.serverId;
            if (sameServer && clean.revision <= snap.snapshot.revision) return false;
        }
        snap = { v: 2, source: "rpc", reloadedAtMs: Date.now(), snapshot: clean };
        lastAttemptMs = snap.reloadedAtMs;
        persistSnap();
        return true;
    }

    function parseCliJson(stdout) {
        if (typeof stdout !== "string" || !stdout.trim()) return null;
        try { return JSON.parse(stdout); } catch (e) { /* fall through to extraction */ }
        const start = stdout.indexOf("{");
        const end = stdout.lastIndexOf("}");
        if (start < 0 || end <= start) return null;
        try { return JSON.parse(stdout.slice(start, end + 1)); } catch (e) { return null; }
    }

    // Cache-only reload via the vendored CLI (`show --json` reads the last
    // known snapshot file; it never asks a provider). Returns true on a
    // usable export. Sets lastError itself on failure.
    function loadCli() {
        fetchKind = "cli";
        return resolveBun()
            .then((bun) => Process.RunAsync({ program: bun, args: [PLUGIN_BIN, "show", "--json"], timeout: 90 }))
            .then((out) => {
                if (!out || !out.ok) {
                    lastError = "Cached snapshot reload failed";
                    return false;
                }
                const data = parseCliJson(out.stdout);
                if (!data || typeof data !== "object" || Array.isArray(data) ||
                    !data.providers || typeof data.providers !== "object" || Array.isArray(data.providers)) {
                    lastError = "Cached snapshot reload returned unexpected JSON";
                    return false;
                }
                snap = { v: 2, source: "cli", reloadedAtMs: Date.now(), data: data };
                lastAttemptMs = snap.reloadedAtMs;
                persistSnap();
                return true;
            })
            .catch(() => {
                lastError = "Cached snapshot reload failed";
                return false;
            });
    }

    function load(reason) {
        const manual = reason === "manual";
        const now = Date.now();
        if (fetching) return;
        if (!manual && lastAttemptMs && now - lastAttemptMs < AUTO_MIN_MS) return;
        fetching = true;
        lastAttemptMs = now;
        changed.Fire();

        const done = () => {
            fetching = false;
            fetchKind = null;
            changed.Fire();
        };

        // Every load tries the RPC first when the host supports it. A past
        // RPC failure only keeps the panel labelled as cache until a call
        // succeeds; it must not suppress automatic retries. The AUTO_MIN_MS
        // throttle above bounds those retries to at most once a minute
        // (manual presses sooner), so recovery needs no manual press/event.
        const useRpc = rpcCapable;
        if (!useRpc) {
            fetchKind = "cli";
            loadCli().then(done, done);
            return;
        }

        const method = manual ? "refresh" : "snapshot";
        fetchKind = manual ? "rpc-refresh" : "rpc-snapshot";
        const input = manual ? { reason: "manual" } : {};
        const opts = { timeout: manual ? RPC_REFRESH_TIMEOUT_S : RPC_SNAPSHOT_TIMEOUT_S };
        if (knownDirectory) opts.directory = knownDirectory;
        let call;
        try {
            call = Server.RpcAsync(RPC_ID, method, input, opts);
        } catch (e) {
            call = Promise.reject(e);
        }
        Promise.resolve(call).then((resp) => {
            const raw = resp && resp.ok ? snapshotFromResponse(resp) : null;
            if (raw) {
                rpcFailed = false;
                lastError = null;
                acceptRpcSnapshot(raw);
                done();
                return null;
            }
            rpcFailed = true;
            lastError = rpcErrorReason(resp, method);
            // Fall back to the honest cache reload in the same attempt.
            return loadCli().then(done, done);
        }).catch((err) => {
            rpcFailed = true;
            lastError = "Server plugin RPC " + method + " failed: " + errorText(err);
            return loadCli().then(done, done);
        });
    }

    // ---- normalization: one row shape for the panel, pill and ages ------------

    function amountTextOf(amount) {
        if (!amount || typeof amount.decimal !== "string") return "";
        const unit = amount.unit || {};
        const suffix = unit.code || unit.unit || unit.symbol || "";
        return suffix ? amount.decimal + " " + suffix : amount.decimal;
    }

    function rowValueTextOf(row) {
        if (typeof row.text === "string" && row.text) return row.text;
        if (row.amount) {
            const t = amountTextOf(row.amount);
            if (row.type === "balance") return t ? t + " left" : t;
            if (row.type === "usage") return t ? t + " used" : t;
            return t;
        }
        if (row.remaining) { const t = amountTextOf(row.remaining); return t ? t + " left" : t; }
        if (row.used && row.limit) return amountTextOf(row.used) + "/" + amountTextOf(row.limit);
        if (row.used) { const t = amountTextOf(row.used); return t ? t + " used" : t; }
        if (typeof row.flag === "boolean") return row.flag ? "Enabled" : "Disabled";
        return "";
    }

    function rpcErrorTextOf(p) {
        if (!p.error) return undefined;
        const code = typeof p.error.code === "string" ? p.error.code : "";
        const detail = typeof p.error.detail === "string" ? p.error.detail : "";
        if (code && detail) return code + ": " + detail;
        return detail || code || "error";
    }

    function normalizeRpc(s) {
        const providers = [];
        (Array.isArray(s.providers) ? s.providers : []).forEach((p) => {
            const label = p.label || p.providerId || "";
            const entries = [];
            (Array.isArray(p.rows) ? p.rows : []).forEach((row) => {
                if (!row || typeof row !== "object") return;
                const account = typeof row.account === "string" && row.account ? " (" + row.account + ")" : "";
                const name = (label + account + " " + (row.label || row.id || p.providerId || "")).trim();
                const entry = {
                    name: name,
                    providerLabel: label,
                    account: typeof row.account === "string" ? row.account : "",
                    rowLabel: row.label || row.id || p.providerId || "",
                    windowLabel: row.window ? (WINDOW_LABELS[row.window] || row.window) : "",
                };
                if (isFiniteNumber(row.percentRemaining)) entry.pct = row.percentRemaining;
                else entry.valueText = rowValueTextOf(row);
                if (typeof row.resetsAt === "string") {
                    const ms = Date.parse(row.resetsAt);
                    if (Number.isFinite(ms)) entry.resetAtMs = ms;
                }
                entries.push(entry);
            });
            let status = "unavailable";
            if (entries.length) status = p.error ? "partial" : "ok";
            else if (p.error) status = "error";
            providers.push({
                id: p.providerId || "",
                label: label,
                status: status,
                fetchedAtMs: isFiniteNumber(p.okAtMs) ? p.okAtMs : undefined,
                checkedAtMs: isFiniteNumber(p.checkedAtMs) ? p.checkedAtMs : undefined,
                refreshing: !!p.refreshing,
                errorText: rpcErrorTextOf(p),
                entries: entries,
            });
        });
        return { providers: providers };
    }

    function normalizeCli(data) {
        const providers = [];
        Object.keys(data.providers).forEach((pid) => {
            const prov = data.providers[pid] || {};
            const entries = [];
            if (Array.isArray(prov.entries)) {
                prov.entries.forEach((e) => {
                    if (!e || typeof e !== "object") return;
                    const entry = {
                        name: e.name || e.id || pid,
                        providerLabel: pid,
                        account: "",
                        rowLabel: e.name || e.id || pid,
                        windowLabel: e.window || "",
                    };
                    if (isFiniteNumber(e.percentRemaining)) entry.pct = e.percentRemaining;
                    else entry.valueText = typeof e.value === "string" ? e.value : "";
                    if (isFiniteNumber(e.resetAt)) entry.resetAtMs = e.resetAt * 1000;
                    entries.push(entry);
                });
            }
            let errorText;
            if (typeof prov.error === "string" && prov.error) errorText = prov.error;
            else if (Array.isArray(prov.errors) && prov.errors.length && prov.errors[0] && typeof prov.errors[0].message === "string") {
                errorText = prov.errors[0].message;
            }
            providers.push({
                id: pid,
                label: pid,
                status: typeof prov.status === "string" ? prov.status : "unavailable",
                fetchedAtMs: isFiniteNumber(prov.fetchedAt) ? prov.fetchedAt * 1000 : undefined,
                refreshing: false,
                errorText: errorText,
                entries: entries,
            });
        });
        return { providers: providers };
    }

    function normalize() {
        if (!snap) return null;
        if (snap.source === "rpc" && snap.snapshot) return normalizeRpc(snap.snapshot);
        if (snap.data) return normalizeCli(snap.data);
        return null;
    }

    function percentRows(norm) {
        const out = [];
        if (!norm) return out;
        norm.providers.forEach((p) => {
            p.entries.forEach((e) => {
                if (!isFiniteNumber(e.pct)) return;
                out.push({
                    name: e.name, providerId: p.id, providerLabel: p.label || p.id,
                    windowLabel: e.windowLabel, pct: e.pct,
                    resetAtMs: e.resetAtMs, fetchedAtMs: p.fetchedAtMs,
                    refreshing: p.refreshing,
                });
            });
        });
        out.sort((a, b) => a.pct - b.pct);
        return out;
    }

    function valueRows(norm) {
        const out = [];
        if (!norm) return out;
        norm.providers.forEach((p) => {
            p.entries.forEach((e) => {
                if (isFiniteNumber(e.pct)) return;
                out.push({
                    name: e.name, windowLabel: e.windowLabel,
                    valueText: e.valueText || "", resetAtMs: e.resetAtMs, fetchedAtMs: p.fetchedAtMs,
                });
            });
        });
        return out;
    }

    function agoText(atMs, nowMs) {
        if (!isFiniteNumber(atMs)) return "";
        const mins = Math.floor((nowMs - atMs) / 60000);
        if (mins < 1) return "just now";
        if (mins < 60) return mins + " min ago";
        if (mins < 1440) return Math.floor(mins / 60) + " h ago";
        return Math.floor(mins / 1440) + " d ago";
    }

    function resetText(resetAtMs, nowMs) {
        if (!isFiniteNumber(resetAtMs)) return "";
        const mins = Math.ceil((resetAtMs - nowMs) / 60000);
        if (mins < 1) return "resets now";
        if (mins < 60) return "resets in " + mins + " min";
        const h = Math.floor(mins / 60);
        const m = mins % 60;
        if (mins < 2880) return "resets in " + h + " h" + (m ? " " + m + " min" : "");
        const d = Math.floor(h / 24);
        const rh = h % 24;
        return "resets in " + d + " d" + (rh ? " " + rh + " h" : "");
    }

    function formatValueText(s) {
        if (typeof s !== "string") return s;
        return s.replace(/\d+\.\d{3,}/g, (m) => { const n = parseFloat(m); return isFiniteNumber(n) ? String(Math.round(n * 100) / 100) : m; });
    }

    function freshnessLine(norm) {
        const now = Date.now();
        let newest;
        let oldest;
        // Prefer providers that actually returned rows; fall back to any
        // timed provider (e.g. an error-only check) when none did.
        const timed = norm.providers.filter((p) => isFiniteNumber(p.fetchedAtMs));
        const withRows = timed.filter((p) => p.entries.length > 0);
        (withRows.length ? withRows : timed).forEach((p) => {
            if (newest === undefined || p.fetchedAtMs > newest) newest = p.fetchedAtMs;
            if (oldest === undefined || p.fetchedAtMs < oldest) oldest = p.fetchedAtMs;
        });
        if (newest === undefined) return "No provider data fetched yet";
        let line = "Provider data fetched " + agoText(newest, now);
        if (oldest !== undefined && oldest < newest) line += " · oldest " + agoText(oldest, now);
        return line;
    }

    function sourceLine() {
        const reloaded = snap && isFiniteNumber(snap.reloadedAtMs) && snap.reloadedAtMs
            ? new Date(snap.reloadedAtMs).toLocaleString()
            : "unknown time";
        if (snap && snap.source === "rpc") return "From the server plugin · snapshot reloaded " + reloaded;
        return "Cached snapshot from disk (not a provider check) · reloaded " + reloaded;
    }

    function loadText() {
        if (fetchKind === "cli") return "Reloading cached snapshot…";
        if (fetchKind === "rpc-refresh") return "Refreshing from providers…";
        return "Loading quota snapshot…";
    }

    function shownPct(n) { return Math.max(0, Math.min(100, Math.round(n))); }
    function pctText(n) { return shownPct(n) + "% left"; }

    // Contract Tone values (success | warning | danger | accent): only the
    // alarming end gets a tone, matching the app pill's low-quota signalling.
    function toneForPct(pct) {
        if (!isFiniteNumber(pct)) return undefined;
        if (pct < 10) return "danger";
        if (pct < 25) return "warning";
        return undefined;
    }

    function compactCount(n) {
        if (!isFiniteNumber(n)) return "";
        if (n >= 1000000) return (Math.round(n / 100000) / 10) + "M";
        if (n >= 1000) return (Math.round(n / 100) / 10) + "k";
        return String(Math.round(n));
    }

    // The percent row for the model the given session runs with (its lowest
    // row), mirroring the app composer's current-model pill. Falls back to
    // null when the host/session does not say, and the pill then shows the
    // globally lowest row instead. Synchronous and cheap, as show() demands.
    function currentModelPercentRow(norm, sessionId) {
        if (!norm || !Sessions || typeof Sessions.Get !== "function" || typeof sessionId !== "string" || !sessionId) return null;
        let session = null;
        try { session = Sessions.Get(sessionId); } catch (e) { return null; }
        const pid = session && session.providerId;
        if (typeof pid !== "string" || !pid) return null;
        const rs = percentRows(norm).filter((r) => r.providerId === pid);
        return rs.length ? rs[0] : null;
    }

    function sessionUsageLine(props) {
        if (!Sessions || typeof Sessions.Get !== "function" || !props || typeof props.sessionId !== "string" || !props.sessionId) return "";
        let session = null;
        try { session = Sessions.Get(props.sessionId); } catch (e) { return ""; }
        if (!session) return "";
        const parts = [];
        const u = session.usage;
        if (u && (u.input || u.output)) {
            parts.push("Session " + compactCount(u.input || 0) + " in · " + compactCount(u.output || 0) + " out");
            if (u.reasoning) parts.push(compactCount(u.reasoning) + " reasoning");
        }
        if (isFiniteNumber(session.cost) && session.cost > 0) parts.push("$" + (Math.round(session.cost * 100) / 100) + " cost");
        return parts.join(" · ");
    }

    const usageWindowAvailable = typeof ctx.AddWindow === "function" && !!(Windows && typeof Windows.Open === "function");

    function openUsageWindow() {
        try { if (Windows && typeof Windows.Open === "function") Windows.Open("usage"); } catch (e) { /* host without aux windows: panel/menu still work */ }
    }

    function buildPanel(view, props) {
        load("auto");
        const kids = [];
        kids.push(ui.row({ gap: 8, w: "full" }, [
            ui.text("Quota left", { size: 14, weight: "semibold" }),
            ui.button({
                text: folded ? "Show all" : "Summary only",
                help: folded ? "Show every quota row, grouped by provider" : "Show one picked row per provider",
                size: "small",
                onPress: view.Handler(() => { folded = !folded; foldSignal.Fire(); }),
            }),
        ]));
        const norm = normalize();
        if (!norm) {
            kids.push(ui.text(
                fetching ? loadText() : ("No quota snapshot yet." + (lastError ? " " + lastError : " Use Refresh below.")),
                { size: 12 }
            ));
        } else {
            kids.push(ui.text(freshnessLine(norm), { color: "text-weak", size: 12 }));
            kids.push(ui.text(sourceLine(), { color: "text-weak", size: 12 }));
            if (fetching) kids.push(ui.text(loadText(), { color: "text-weak", size: 12 }));
            else if (lastError) kids.push(ui.text(lastError, { color: "status-danger", size: 12 }));

            const now = Date.now();
            const totalEntries = norm.providers.reduce((n, p) => n + (Array.isArray(p.entries) ? p.entries.length : 0), 0);
            if (!totalEntries) {
                kids.push(ui.text("No quota rows in the snapshot yet.", { size: 12 }));
            }
            const entryTitle = (p, e, showAccount) => {
                let title = e.rowLabel || e.name || p.label || p.id || "Quota";
                const provider = p.providerLabel || p.label || p.id || "";
                if (provider && title.toLowerCase().indexOf(provider.toLowerCase()) === 0) {
                    title = title.slice(provider.length).replace(/^[\s\-·]+/, "").trim();
                }
                if (showAccount && e.account && title.indexOf(e.account) < 0) title = e.account + " · " + title;
                if (e.windowLabel && title.toLowerCase().indexOf(e.windowLabel.toLowerCase()) < 0) {
                    title += " · " + e.windowLabel;
                }
                return title || provider || "Quota";
            };
            // Mirror the OpenCode app panel: one provider name line, then that
            // provider's quota rows underneath. Per-row fetched ages are kept out
            // of the list (the header summarizes them) so resets stay readable.
            norm.providers.forEach((p) => {
                const groupKids = [];
                const entries = Array.isArray(p.entries) ? p.entries : [];
                const accounts = [];
                entries.forEach((e) => { if (e.account && accounts.indexOf(e.account) < 0) accounts.push(e.account); });
                if (entries.length || p.status === "partial") {
                    const header = (p.label || p.id || "Provider") + (accounts.length === 1 ? " (" + accounts[0] + ")" : "");
                    groupKids.push(ui.text(header, { size: 13, weight: "semibold" }));
                }
                if (p.status === "partial" && p.errorText) {
                    groupKids.push(ui.text(p.label + ": partial — " + p.errorText, { color: "status-danger", size: 12 }));
                } else if (p.status === "error" && !entries.length) {
                    groupKids.push(ui.text(p.label + ": " + (p.errorText || "error") + (isFiniteNumber(p.fetchedAtMs) ? " · checked " + agoText(p.fetchedAtMs, now) : (isFiniteNumber(p.checkedAtMs) ? " · checked " + agoText(p.checkedAtMs, now) : "")), { color: "status-danger", size: 12 }));
                } else if (p.status === "unavailable") {
                    groupKids.push(ui.text(p.label + ": " + (p.refreshing ? "checking…" : "not checked yet"), { color: "text-weak", size: 12 }));
                }
                const shownEntries = folded && entries.length > 1
                    ? [entries.reduce((best, e) => (isFiniteNumber(e.pct) && (!isFiniteNumber(best.pct) || e.pct < best.pct) ? e : best), entries[0])]
                    : entries;
                shownEntries.forEach((e) => {
                    const title = entryTitle(p, e, accounts.length > 1);
                    const rowKids = [];
                    if (isFiniteNumber(e.pct) && typeof ui.progressCircle === "function") {
                        rowKids.push(ui.progressCircle({
                            percentage: shownPct(e.pct),
                            appearance: "compact",
                            size: 14,
                            progress: e.pct < 25 ? "status-danger" : "status-success",
                        }));
                    }
                    rowKids.push(ui.text(title, { size: 12 }));
                    if (isFiniteNumber(e.pct)) {
                        const mp = { value: shownPct(e.pct), text: pctText(e.pct), size: 12, weight: "semibold" };
                        if (e.pct < 25) mp.color = "status-danger";
                        rowKids.push(ui.metric(mp));
                    } else {
                        rowKids.push(ui.text(formatValueText(e.valueText) || "—", { size: 12, weight: "semibold" }));
                    }
                    if (p.refreshing) rowKids.push(ui.text("checking…", { color: "text-weak", size: 12 }));
                    else if (isFiniteNumber(e.resetAtMs)) rowKids.push(ui.text(resetText(e.resetAtMs, now), { color: "text-weak", size: 12 }));
                    groupKids.push(ui.row({ gap: 8, w: "full" }, rowKids));
                });
                if (groupKids.length) kids.push(ui.col({ gap: 4, w: "full" }, groupKids));
            });
            const usageLine = sessionUsageLine(props);
            if (usageLine) kids.push(ui.text(usageLine, { color: "text-weak", size: 12 }));
        }
        const rpcLabel = rpcCapable && !rpcFailed;
        kids.push(ui.button({
            text: fetching ? loadText() : (rpcLabel ? "Refresh from providers" : "Reload cache"),
            help: rpcLabel
                ? "Asks every provider for fresh quota now (server plugin manual refresh)"
                : "Reloads the last known cached snapshot; providers are not asked",
            size: "small",
            disabled: fetching,
            loading: fetching,
            onPress: view.Handler(() => load("manual")),
        }));
        if (usageWindowAvailable) {
            kids.push(ui.button({
                text: "Open usage window",
                help: "Opens the Quota usage window for this folder and session",
                size: "small",
                onPress: view.Handler(() => openUsageWindow()),
            }));
        }
        return ui.col({ w: "full", pad: 16, gap: 12, fill: "bg-base" }, kids);
    }

    ctx.AddPanel({
        id: "main",
        title: "Quota",
        description: "Quota left by provider (opencode-quota server plugin snapshot)",
        render: (view, props) => {
            noteDirectory(props && props.directory);
            return view.Memo("panel", panelVersion(), () => buildPanel(view, props));
        },
    });

    ctx.AddComposerPill({
        id: "lowest",
        show: (props) => {
            noteDirectory(props && props.directory);
            const norm = normalize();
            const rs = percentRows(norm);
            if (!rs.length) { load("auto"); return null; }
            // The current model's limit when the host says which model this
            // session runs (Sessions.Get), else the globally lowest row.
            const r = currentModelPercentRow(norm, props && props.sessionId) || rs[0];
            const age = isFiniteNumber(r.fetchedAtMs) ? " · fetched " + agoText(r.fetchedAtMs, Date.now()) : "";
            const pillView = { label: "Quota " + pctText(r.pct), title: r.name + age, icon: "status" };
            const tone = toneForPct(r.pct);
            if (tone) pillView.tone = tone;
            return pillView;
        },
        renderMenu: (view, props) => {
            noteDirectory(props && props.directory);
            return view.Memo("pill-menu", panelVersion(), () => buildPanel(view, props));
        },
    });

    // Titlebar pill (contract 1.15): the first two providers by their lowest
    // row, then "+N" — the collapsed-sidebar summary, as in the app. Click
    // toggles the side panel.
    if (typeof ctx.AddTitlebarItem === "function") {
        ctx.AddTitlebarItem({
            id: "quota",
            show: () => {
                const norm = normalize();
                const rs = percentRows(norm);
                if (!rs.length) {
                    load("auto");
                    return fetching ? { label: "Quota…", icon: "status", busy: true } : null;
                }
                const parts = [];
                let counted = 0;
                norm.providers.forEach((p) => {
                    const prs = rs.filter((r) => r.providerId === p.id);
                    if (!prs.length) return;
                    counted += 1;
                    if (parts.length < 2) parts.push((p.label || p.id) + " " + shownPct(prs[0].pct) + "%");
                });
                const more = counted - parts.length;
                const lowest = rs[0];
                return {
                    label: parts.join(" · ") + (more > 0 ? " +" + more : ""),
                    title: "Quota — lowest: " + lowest.name + " " + pctText(lowest.pct),
                    icon: "status",
                    busy: !!fetching,
                };
            },
            run: () => Layout.TogglePanel("main"),
        });
    }

    // Auxiliary usage window (contract 1.14+): the same panel content in its
    // own window, opened from the panel button and mirroring the app's
    // usage window instead of only ever living in the side region.
    if (typeof ctx.AddWindow === "function") {
        ctx.AddWindow({
            id: "usage",
            title: "Quota usage",
            width: 560,
            height: 640,
            render: (view, props) => {
                noteDirectory(props && props.directory);
                return view.Memo("usage-window", panelVersion(), () => buildPanel(view, props));
            },
        });
    }

    ctx.AddCommand({
        id: "toggle",
        title: "Quota: Toggle panel",
        slash: { name: "quota" },
        run: () => Layout.TogglePanel("main"),
    });

    ctx.AddCommand({
        id: "refresh",
        title: rpcCapable ? "Quota: Refresh from providers" : "Quota: Reload cache",
        run: () => load("manual"),
    });

    Server.OnEvent("session.execution.succeeded").Connect(() => load("auto"));

    // Pushed snapshots: the server plugin emits `changed` after provider
    // fetches, so this panel follows background refreshes without polling.
    try {
        Server.OnEvent("rpc." + RPC_ID + ".changed").Connect((event) => {
            if (event && typeof event.directory === "string" && event.directory && knownDirectory && event.directory !== knownDirectory) return;
            const raw = snapshotFromPayload(event && event.data);
            if (raw && Array.isArray(raw.providers) && acceptRpcSnapshot(raw)) {
                rpcFailed = false;
                lastError = null;
                changed.Fire();
            }
        });
    } catch (e) { /* older hosts without RPC events: snapshot/refresh still work */ }

    // Ticking clock (contract globals): redraw once a minute so relative
    // resets and fetched ages stay honest. Render-only — never loads data.
    const tickTimer = setInterval(() => { changed.Fire(); }, 60000);
    if (tickTimer && typeof tickTimer.unref === "function") tickTimer.unref();
    try {
        if (ctx.Disposing && typeof ctx.Disposing.Connect === "function") {
            ctx.Disposing.Connect(() => { try { clearInterval(tickTimer); } catch (e) {} });
        }
    } catch (e) {}

    load("auto");
});
