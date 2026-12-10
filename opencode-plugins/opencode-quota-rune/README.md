# opencode-quota-rune

Rune-native visual companion for the vendored @slkiser/opencode-quota
plugin in ../opencode-quota/. The server plugin keeps doing provider
checks, pricing, and the AGY CLI credential patch; this Psychoscript
(CommonJS) window plugin only renders:

- a side-region Quota panel (ctx.AddPanel): providers sorted by
  lowest percent remaining, metric + reset time per window, Refresh button
- a composer pill (ctx.AddComposerPill) showing the lowest quota,
  opening the same panel content as its menu
- palette/slash commands: Quota: Toggle panel (/quota), Quota: Refresh

Data path: on open, after each assistant turn, and on Refresh it spawns
the vendored plugin CLI (bun, dist/bin/opencode-quota.js show --json,
last-known snapshot) via the Process service, caches the parsed snapshot
in the plugin Store, and redraws via signal. Bun is resolved by probing
mise installs, then bun on PATH.

Install: the repo dir is symlinked to
~/.local/share/rune-opencode/plugins/opencode-quota-rune. First run asks
the Rune trust prompt (plugin can run programs via Process). Titlebar
pill (AddTitlebarItem) is intentionally omitted in v1.

Requires the vendored plugin at the absolute path in init.js
(~/Projects/orchengine-tools/opencode-plugins/opencode-quota) with
node_modules installed there (npm install --legacy-peer-deps).
