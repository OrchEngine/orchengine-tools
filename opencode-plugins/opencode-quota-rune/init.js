// OpenCode Quota for Rune: side panel + composer pill over the vendored
// @slkiser/opencode-quota CLI snapshot (show --json, last-known cache).
// The vendored server plugin (../opencode-quota) does provider checks and
// pricing; this window half only spawns its CLI and renders rows.
const plugin = require("@opencode/plugin");
const ui = require("@opencode/ui");

const PLUGIN_BIN = "/home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-quota/dist/bin/opencode-quota.js";

module.exports = plugin.defineWindow((ctx) => {
    const Process = ctx.GetService("Process");
    const Layout = ctx.GetService("Layout");
    const Server = ctx.GetService("Server");
    const Store = ctx.GetService("Store");
    const changed = ctx.CreateSignal();
    const snapStore = Store.Value("snapshot", "");

    let snap = null;
    try { snap = JSON.parse(snapStore.Get()); } catch (e) { snap = null; }
    let lastFetch = snap && snap.at ? snap.at : 0;
    let fetching = false;
    let bunPath = null;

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

    function refresh(force) {
        const now = Date.now();
        if (fetching) return;
        if (!force && snap && now - lastFetch < 120000) return;
        fetching = true;
        resolveBun()
            .then((bun) => Process.RunAsync({ program: bun, args: [PLUGIN_BIN, "show", "--json"], timeout: 90 }))
            .then((out) => {
                fetching = false;
                if (!out.ok) { changed.Fire(); return; }
                try {
                    const data = JSON.parse(out.stdout);
                    snap = { at: Date.now(), data: data };
                    lastFetch = snap.at;
                    snapStore.Set(JSON.stringify(snap));
                } catch (e) { /* keep the previous snapshot */ }
                changed.Fire();
            })
            .catch(() => { fetching = false; changed.Fire(); });
    }

    function rows() {
        if (!snap || !snap.data || !snap.data.providers) return [];
        const out = [];
        Object.keys(snap.data.providers).forEach((pid) => {
            const prov = snap.data.providers[pid];
            if (!prov || prov.status !== "ok" || !Array.isArray(prov.entries)) return;
            prov.entries.forEach((e) => {
                if (typeof e.percentRemaining !== "number") return;
                out.push({ provider: pid, name: e.name || e.id || pid, window: e.window || "", pct: e.percentRemaining, resetAt: e.resetAt });
            });
        });
        out.sort((a, b) => a.pct - b.pct);
        return out;
    }

    function pctText(n) { return Math.round(n) + "% left"; }

    function buildPanel(view) {
        refresh(false);
        const kids = [];
        kids.push(ui.text("Quota left", { size: 13, weight: "semibold" }));
        if (!snap) {
            kids.push(ui.text(fetching ? "Loading quota snapshot..." : "No quota snapshot yet. Open Quota: Refresh from the command palette.", { color: "text-weak" }));
        } else {
            kids.push(ui.text("Updated " + new Date(snap.at).toLocaleString() + (snap.data.fromCache ? " (cached snapshot)" : ""), { color: "text-weak", size: 11 }));
            const rs = rows();
            if (!rs.length) kids.push(ui.text("No comparable quota percentages in the snapshot.", { color: "text-weak" }));
            rs.forEach((r) => {
                const mp = { value: r.pct, text: pctText(r.pct), size: 12, weight: "semibold" };
                if (r.pct < 25) mp.color = "status-danger";
                kids.push(ui.row({ gap: 8, w: "full" }, [
                    ui.text(r.name + (r.window ? " - " + r.window : ""), { size: 12 }),
                    ui.metric(mp),
                ]));
                if (r.resetAt) kids.push(ui.text("resets " + new Date(r.resetAt * 1000).toLocaleString(), { color: "text-weak", size: 11 }));
            });
        }
        kids.push(ui.button({ text: "Refresh", size: "small", onPress: view.Handler(() => refresh(true)) }));
        return ui.col({ w: "full", pad: 16, gap: 10, fill: "bg-base" }, kids);
    }

    ctx.AddPanel({
        id: "main",
        title: "Quota",
        description: "Quota left by provider (opencode-quota snapshot)",
        render: (view, props) => view.Memo("panel", changed.Version(), () => buildPanel(view)),
    });

    ctx.AddComposerPill({
        id: "lowest",
        show: (props) => {
            const rs = rows();
            if (!rs.length) { refresh(false); return null; }
            const r = rs[0];
            return { label: "Quota " + pctText(r.pct), title: r.name };
        },
        renderMenu: (view, props) => view.Memo("pill-menu", changed.Version(), () => buildPanel(view)),
    });

    ctx.AddCommand({
        id: "toggle",
        title: "Quota: Toggle panel",
        slash: { name: "quota" },
        run: () => Layout.TogglePanel("main"),
    });

    ctx.AddCommand({
        id: "refresh",
        title: "Quota: Refresh",
        run: () => refresh(true),
    });

    Server.OnEvent("session.execution.succeeded").Connect(() => refresh(false));
    refresh(false);
});
