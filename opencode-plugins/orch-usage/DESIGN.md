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
| `orch-usage review ...` | phase 2 (usage-review port) |

`--credentials-stdin` reads `{"credentials":[Credential...]}`. `--record`
appends one `Reading` per percent row to the history database (equal to the
row's latest stored reading → skipped). Rows of a provider with `ok = false` are
recorded too (a multi-login provider fails when one login does, yet the other
logins' rows are good); `stale` rows are never recorded.

## Paths

- OpenCode database: `$XDG_DATA_HOME/opencode/opencode.db` (default `~/.local/share`).
- History: `$XDG_STATE_HOME/orch-usage/history.sqlite` (default `~/.local/state`).
- Plan prices: embedded `src/data/plans.json`, overridable by
  `$XDG_CONFIG_HOME/orch-usage/plans.json`. Shape:
  `{"plans": {"<provider_id>": {"<plan>": USD}}, "providers": {"<provider_id>": USD}, "pools": {"<provider_id>[.<pool>]": USD},
  "credentials": {"<credential_id>": USD}}`; a credential price beats a pool price,
  which beats the price of the pool's plan (latest non-empty `Reading.plan`), which beats the provider default. Override entries replace embedded ones key by key.

## Providers (phase 1)

Only the providers in use: `openai` (ChatGPT plans, one row set per login),
`anthropic`, `google-agy` (Antigravity: `gemini` and `claude_gpt` pools),
`opencode-go`. Reference implementations: `opencode-plugins/opencode-quota/src/providers/*.ts`
and `src/lib/*.ts`.

### Rate limits: cooldown and last-good rows

The binary is stateless, but the server plugin samples every few minutes, so a
provider that answers 429 would be hit again and again. The history database
therefore also holds `provider_state(source_key, retry_after_ms, strikes,
last_ok_ms, last_rows_json)`, one row per fetch unit (`<provider_id>.<credential
key | account key>`, never a secret; `strikes` counts consecutive rate limits
and is the one column beyond the four first sketched).

- Every success stores the unit's rows as JSON and clears the cooldown.
- A 429, or a 503 with `Retry-After`, sets `retry_after_ms`: the `Retry-After`
  delay (seconds or HTTP date, kept within 1 s..24 h) or, without one, 5, 10,
  20, 40 then 60 minutes for each consecutive rate limit. A success resets it.
- A unit still in cooldown makes no request. It returns its last good rows
  with `Row.stale = true` and `detail_text` "cached 12m ago · rate limited,
  retry in 8m", and its provider stays `ok = true`; with no cache it is
  `ok = false` ("Claude is rate limiting quota checks, retry in 8m").
- `stale` rows are display-only: `--record` skips them, so a cached value never
  makes a fake flat interval in the history.
- Minimum fetch spacing, from `last_ok_ms`: Claude at least 5 minutes between
  requests per login, the other providers 1 minute. Inside it the unit makes no
  request and returns its last good rows, `stale`, with "cached 2m ago" (no new
  success, no strike). A manual refresh therefore gets cached rows.
- If the database cannot be opened, quota checks run without cooldown or
  spacing; it never fails the command.

## Server plugin (`plugin/`)

JS with `// @ts-check` + JSDoc, checked by `tsc --noEmit` (`allowJs`,
`checkJs`) against `@opencode/plugin` types. Registers RPC id
`orchengine.usage`:

- `snapshot` → last `Snapshot` (cached in memory), `refresh` → run `quota --record --json`.
- `allowance` → `allowance --json`.
- event `changed` → every new snapshot.

A timer (default 10 min, `ORCH_USAGE_INTERVAL_MS`) runs `refresh`; the binary
also enforces a per-provider minimum spacing (Anthropic 5 min). `/quota` and `/allowance` slash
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
