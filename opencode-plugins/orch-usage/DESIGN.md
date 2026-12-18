# orch-usage design

orch-usage replaces the `opencode-quota` fork, `opencode-quota-rune` and
`opencode-usage-review` with one Zig backend and two thin UIs.

```
Rune desktop (Psychoscript, JSDoc)  --Server.RpcAsync-->  server plugin (JS, JSDoc)
OpenCode TUI (TUI part, JSDoc)      --RPC-------------->    | spawns per request,
any terminal  ------------------------------------------>  orch-usage (Zig)  <- credentials on stdin
                                                            |-> provider quota APIs
                                                            |-> opencode.db (read-only)
                                                            '-> history.sqlite (own)
```

## Rules

- **All logic lives in Zig.** Provider checks, sampling, history, pricing,
  allowance math, usage review, and display formatting (`value_text`,
  `detail_text`). The JS parts only forward requests and draw what they get.
- **OpenCode owns logins.** The Zig binary never refreshes an OAuth token or
  writes a credential: refresh tokens rotate, so refreshing outside OpenCode
  could log the user out. The server plugin reads logins through OpenCode's
  integration API (which refreshes them) and passes them on stdin. The
  standalone CLI reads them read-only from `opencode.db`; an expired one is
  reported as an error row.
- **Stateless process.** No daemon. The server plugin runs the binary per
  request and on a sampling timer. The only state is `history.sqlite`.
- **JSON wire = `types.zig`.** `--json` prints `std.json.Stringify` of the
  types in `src/types.zig`, snake_case. JS consumers read those names.
- Zig code follows `zig/docs/allocation-rules.md` (capabilities at the
  boundary, one init/deinit, arenas per command) and must pass `zig fmt`,
  `zig build test`, and the repo's zlint (`zig/bin/zlint-orche -c zig/zlint.json`).
- Zig is 0.17.1 (std.Io era). Check APIs against
  `$(zig env | jq -r .lib_dir)/std`, not memory.

## CLI

| Command | Output |
|---|---|
| `orch-usage quota [--json] [--provider ID] [--record] [--credentials-stdin]` | `types.Snapshot` |
| `orch-usage allowance [--json] [--provider ID] [--days N]` | `types.AllowanceReport` |
| `orch-usage integrations [--json]` | `{"integration_ids":[...]}`: the OpenCode logins the providers use; the server plugin resolves only these |
| `orch-usage import-history [PATH]` | imports the PR #145 `allowance-history.jsonl` |
| `orch-usage review [report] [--day today\|yesterday\|YYYY-MM-DD \| --days N] [--json] [--text] [--out FILE] [--no-save] [--no-quota] [--db PATH]` | Markdown report; `--json` is `review_types.ReviewReport`, `--text` a compact summary |
| `orch-usage review week` | `report --days 7` |
| `orch-usage review labels list \| set ID useful\|rework\|abandoned\|explore [--note T] [--task T] \| remove ID` | outcome labels |
| `orch-usage review done add TEXT... [--session ID] [--tag T] \| list [--days N]` | done items |
| `orch-usage review history list \| show KEY \| compare [CURRENT [PREVIOUS]]` | saved report snapshots |
| `orch-usage review doctor` | database health check |

`--credentials-stdin` reads `{"credentials":[Credential...]}`. `--record`
appends one `Reading` per percent row to the history database (equal to the
row's latest stored reading → skipped).

## Paths

- OpenCode database: `$XDG_DATA_HOME/opencode/opencode.db` (default `~/.local/share`).
- History: `$XDG_STATE_HOME/orch-usage/history.sqlite` (default `~/.local/state`).
- Plan prices: embedded `src/data/plans.json`, overridable by
  `$XDG_CONFIG_HOME/orch-usage/plans.json`. Shape:
  `{"plans": {"<provider_id>": {"<plan>": USD}}, "providers": {"<provider_id>": USD}, "pools": {"<provider_id>[.<pool>]": USD},
  "credentials": {"<credential_id>": USD}}`; a credential price beats a pool price,
  which beats the price of the pool's plan (latest non-empty `Reading.plan`), which beats the provider default. Override entries replace embedded ones key by key.

## Usage review (`orch-usage review`)

Port of `opencode-usage-review` (TypeScript, same sections: quota, at a glance,
activity attribution, agent economics, exploration, rework hotspots, top
sessions, model mix, leaks, outcome labels, done, experiments, appendix).

- Reads `opencode.db` read-only (`opencode_review_db.zig`): sessions
  (`session_v2`), messages in the range, and tool calls from `session_part`
  rows (OpenCode 2) or from the assistant message's `content` array (older
  rows). Fork copies are skipped by `seq` against `fork_boundary`.
- List value = `pricing.apiCostUsd` (free models cost 0; unpriced steps are
  counted and excluded). Quota lines are the latest stored reading of each row
  from `history.sqlite` (`orch-usage quota --record`); no network.
- One model: `review_types.ReviewReport` is what the metrics code builds and what
  `--json` prints (snake_case; `*_text` fields are display-ready).
- State, in the TypeScript review's directory so existing files carry over:
  `$XDG_STATE_HOME/opencode-usage-review/{labels.json,done.json,history/,daily/,weekly/,latest.md,latest-week.md,logs/}`.
  `labels.json` and `done.json` keep the TypeScript format (camelCase,
  `version: 1`). New snapshots in `history/<key>.json` are
  `{"version":2,"key":...,"report":<ReviewReport>}`; version 1 snapshots written
  by the TypeScript review still list and compare (not `history show`).
- `systemd/` has the daily timer and `daily-report.sh` (not installed by the build).

## Providers (phase 1)

Only the providers in use: `openai` (ChatGPT plans, one row set per login),
`anthropic`, `google-agy` (Antigravity: `gemini` and `claude_gpt` pools),
`opencode-go`. Reference implementations: `opencode-plugins/opencode-quota/src/providers/*.ts`
and `src/lib/*.ts`.

## Server plugin (`plugin/`)

JS with `// @ts-check` + JSDoc, checked by `tsc --noEmit` (`allowJs`,
`checkJs`) against `@opencode/plugin` types. Registers RPC id
`orchengine.usage`:

- `snapshot` → last `Snapshot` (cached in memory), `refresh` → run `quota --record --json`.
- `allowance` → `allowance --json`.
- event `changed` → every new snapshot.

A timer (default 5 min) runs `refresh`. `/quota` and `/allowance` slash
commands post the text output into the session (works in every client). The
TUI part is optional and only draws RPC results.

## Rune plugin (`rune/`)

Psychoscript CommonJS with JSDoc types (Rune's `plugins/tsconfig.json`
checks plain `.js`). Panel + composer pill + Allowance view, all from
`Server.RpcAsync("orchengine.usage", ...)` and `Server.OnEvent`. No process
spawning, no local computation beyond layout.

## Allowance model

A multiplier is plan dollars consumed per real-API dollar for one model in
one pool: 1% of a window costs `plan_usd_month × window_share / 100`, compared
with the message's API price. Intervals between two readings of the same row
are attributed when one model dominates the pool's messages in that interval.
The PR #145 TypeScript estimator (`feat/quota-allowance`,
`opencode-plugins/opencode-quota/src/core/allowance*.ts`) and its tests
(`scripts/test-allowance.mjs`) are the reference, with these fixes:

1. Free/Zen models (`provider = opencode`, `*-free`) never count toward a pool.
2. Messages are attributed to an account by `credential_id`; a row with a
   `credential_id` only sees that login's messages.
3. Consecutive readings with the same percent and reset epoch collapse to the
   earliest.
4. A pool with no explicit model-family routing uses the provider's whole
   message list.
5. One observation window per pool (shortest window with readings), so one
   burn is not counted once per window.
6. Calibration between windows only over spans where both were tracked.
