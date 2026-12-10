# opencode-quota-rune

Rune-native visual companion for the vendored @slkiser/opencode-quota
plugin in ../opencode-quota/. The server plugin keeps doing provider
checks, pricing, and the AGY CLI credential patch; this Psychoscript
(CommonJS) window plugin only renders:

- a side-region Quota panel (ctx.AddPanel): percent rows sorted by
  lowest percent remaining, then value rows (balances, usage, flags),
  partial/error/unavailable provider lines, metric + fetched age +
  reset time per row, and a Refresh button
- a composer pill (ctx.AddComposerPill) showing the current model's
  limit when the host's Sessions service says which model the session
  runs, else the lowest quota; icon + tone (danger <10%, warning <25%)
  follow the shown percent, and the pill opens the same panel content
  as its menu
- a titlebar pill (ctx.AddTitlebarItem) naming the first two providers
  by their lowest row, then "+N"; clicking toggles the side panel
- an auxiliary usage window (ctx.AddWindow + the Windows service,
  contract 1.14+) with the same panel content, opened from the panel's
  "Open usage window" button, mirroring the app's usage window
- palette/slash commands: Quota: Toggle panel (/quota), and
  Quota: Refresh from providers (or Quota: Reload cache on hosts
  without the RPC service)

Data path (primary): the server plugin RPC via `Server.RpcAsync`
(contract 1.15+; `POST /api/rpc/slkiser.opencode-quota/<method>`):

- automatic loads call `snapshot` (last known rows, instantly; the
  server starts a background provider check when one is due and pushes
  the result on the RPC `changed` event, which this plugin follows)
- the Refresh button / command calls `refresh` with
  `{ reason: "manual" }`, which asks every provider for fresh quota now
  and returns the new snapshot

This is a genuine provider refresh: unlike the CLI below, the manual
RPC bypasses the store's poll intervals and waits for the checks.

Data path (fallback): when the host has no `RpcAsync` (contract < 1.15)
or the server plugin is not loaded for the folder, it spawns the
vendored plugin CLI (`bun dist/bin/opencode-quota.js show --json`) via
the Process service. That command only reads the last known snapshot
file — it never asks a provider. The button is then labelled
"Reload cache", the panel says "Cached snapshot from disk (not a
provider check)", and the RPC failure reason is shown.

Layout: like the OpenCode app quota panel, providers are grouped under
their provider name, with that provider's rows underneath. Percent rows
carry a small progress ring (`ui.progressCircle`, compact) when the host
provides it. The header's "Summary only" toggle folds the panel to one
picked row per provider (its lowest percent row), as a glanceable
summary; "Show all" expands it again. A one-minute tick (contract
`setInterval`) redraws relative ages and reset countdowns ("resets in
2 d 4 h") without loading data. When the Sessions service is available,
the panel footer shows the session's token usage and cost. Freshness is
summarized in the header from when providers last fetched/answered
(`okAtMs` over RPC, `fetchedAt` in the CLI export), never from the time
this plugin re-read a snapshot; the re-read time is shown separately,
labelled "reloaded". Rows show their relative reset time when they
have one.
Partial providers (some rows plus an error) keep their rows and show
the error; value rows without a percent are shown under their provider
instead of dropped.

Automatic loads are throttled to one per minute (manual presses are
single-flight but always allowed), so a failing backend cannot spin a
render → load → render retry loop. A failed RPC does not suppress
later automatic retries: each automatic attempt tries RPC first (at
most once per minute) and falls back to cache for that attempt; the
button stays labelled "Reload cache" until an RPC call succeeds.

Bun is resolved by probing mise installs, then bun on PATH.

Cache: the last snapshot is kept in the plugin Store (RPC snapshots
are trimmed to provider rows and times) and redrawn via signal. The
Store is treated as an optional cache only: if it is unavailable or
its shape differs, setup and rendering continue with an in-memory
snapshot instead of blocking.

Install: the repo dir is symlinked to
~/.local/share/rune-opencode/plugins/opencode-quota-rune. First run asks
the Rune trust prompt (plugin can run programs via Process).

Requires the vendored plugin at the absolute path in init.js
(~/Projects/orchengine-tools/opencode-plugins/opencode-quota) for the
CLI fallback, with dependencies installed there from the verified lockfile
(`npm ci --ignore-scripts` in ../opencode-quota). The RPC path needs the
server plugin loaded in OpenCode for the current folder.

Tests: `node tests/fixture-harness.js` runs the plugin against stubbed
Rune host services and fixture RPC/CLI payloads.
