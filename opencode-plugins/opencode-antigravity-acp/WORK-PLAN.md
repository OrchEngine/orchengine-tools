# Work plan: shared instructions + shared tools for the Antigravity provider

Goal: make `antigravity/*` sessions use the same `AGENTS.md` rules and the same MCP tools as normal OpenCode sessions,
without changing the live plugin until the change has been tested.

## Repository layout

- Live plugin (currently loaded by OpenCode): `/home/mororo250/.config/opencode/plugins/antigravity`
- Staging worktree for this work: `/home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-antigravity-acp`
- Baseline commit: `5c0adf2` on `main`
- Working branch: `work/shared-instructions-and-mcp`

`node_modules/` is gitignored; the ACP SDK and zod are vendored under `vendor/` so the plugin loader can resolve them.

## Known current state

- The live plugin and staging baseline match (`diff -rq` shows only `.gitignore` and `WORK-PLAN.md` differ). Temporary
  debug instrumentation is already gone.
- `antigravity/session.ts` already maps ACP `session/request_permission` to OpenCode `ctx.permission.assert(...)`,
  though `agy acp` only asks when its own mode requires confirmation.

## What the probe & type inspection showed

- `options.prompt[0]` is a `system` message whose `content` is a **string** (~15 KB) containing blocks of the form
  `Instructions from: /path/to/AGENTS.md` followed by that file's text (terminated by `Today's date:` / `<env>` or
  another `Instructions from:` block). Global and workspace `AGENTS.md` rules are both present there.
- `options.prompt[1]` is a `user` message whose `content` is an array of `{ type: "text", text }` parts.
- `ctx.mcp.list()` only returns server status (`{ name, status }`), **not** server config. Server configs
  (`Mcp.ServerConfig`: `LocalConfig` / `RemoteConfig`) come from `ctx.mcp.transform((editor) => editor.list())`.
- The vendored ACP SDK's `NewSessionRequest` accepts `mcpServers`, and `McpServerStdio` is
  `{ name, command, args, env }` (`env` is `Array<{ name, value }>`). OpenCode's `zig` MCP entry is local, so it can be
  translated directly.

## Tasks (in order)

1. Extract `Instructions from:` blocks from system messages in `language-model/antigravity-language-model.ts` (handling
   both string and part-array content), pass them on `AntigravitySession.Request.instructions`, and prepend them in
   `<host-instructions>` tags in `antigravity/session.ts` **only on the first turn** of a CLI conversation so they are
   not repeated on every turn.
2. In `index.ts`, capture MCP server configs via `ctx.mcp.transform((editor) => ...)`, translate enabled `LocalConfig`
   entries to ACP `McpServerStdio` (skipping `disabled === true` and skipping `RemoteConfig` with a clear comment), and
   pass them into `AntigravitySession.make({ mcpServers })` → `session.ts` → `acp-client.ts` →
   `newSession({ cwd, mcpServers })`.
3. Update `README.md` with the new behavior and how to verify it.
4. Commit each task separately on `work/shared-instructions-and-mcp`.

## Verification before promotion

- Syntax/typecheck the modified TypeScript files (`bun` / `node --experimental-strip-types` or `tsc` if available).
- Point the plugin entry in `/home/mororo250/.config/opencode/opencode.json` temporarily at this staging directory
  (keep a backup of the original config).
- Restart the OpenCode service so nested plugin modules reload: `opencode service restart`.
- `opencode plugin list` still shows `opencode.provider.antigravity`.
- In a fresh session, test both global and workspace rules:
  `opencode run -m 'antigravity/gemini-3.8-flash#high' 'What GitHub identity and repository rules apply here?'`
  and confirm it cites `mororo250` (from `~/.config/opencode/AGENTS.md`) and OrchEngine rules (from `~/Projects/AGENTS.md`).
- Ask for a Zig MCP tool by name (e.g. `zig_workspace_symbols`) and confirm the Antigravity agent can call it.
- Confirm no debug file is written and no provider errors appear in
  `/home/mororo250/.local/share/opencode/log/opencode.log`.

## Verification results (2026-11-27, branch `work/shared-instructions-and-mcp`)

- Disabled duplicate global plugin directories by moving `/home/mororo250/.config/opencode/plugins/antigravity` and
  `/home/mororo250/.config/opencode/plugins/antigravity-dev` to `/home/mororo250/.local/share/opencode/plugins-disabled/`.
- Fixed `index.ts` (`cfa158e`) to import `define` from `@opencode/plugin/effect/plugin` instead of `@opencode/plugin/effect`
  (OpenCode v2.3.2 does not export `define` from `@opencode/plugin/effect`).
- `opencode plugin list` shows a single `opencode.provider.antigravity` entry sourced from
  `/home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-antigravity-acp`, and `opencode models | grep '^antigravity/'` lists 9 models.
- Instruction forwarding verified with
  `opencode run -m 'antigravity/gemini-3.8-flash#high' 'What repository rules apply here? Answer with the first two bullets you received.'`:
  the response cited both `/home/mororo250/Projects/AGENTS.md` (OrchEngine issue types `--type Feature`/`Task`) and
  `~/.config/opencode/AGENTS.md` (`mororo250` GitHub identity).
- MCP forwarding verified with
  `opencode run -m 'antigravity/gemini-3.8-flash#high' 'Use the zig_workspace_symbols MCP tool to search for "add" and report whether the tool call succeeded.'`:
  `mcp_zig_zig_workspace_symbols` executed and succeeded.
- `/home/mororo250/.local/share/opencode/log/opencode.log` shows no new warnings or errors for the current service run
  (`run=77cd8779`).
- Kept `/home/mororo250/.config/opencode/opencode.json` pointing at `/home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-antigravity-acp`
  with the stale global directories disabled; awaiting explicit approval before any promotion, push, or merge to `main`.

## Promotion and rollback

- Promotion: back up the live plugin directory, copy the staged files (excluding `node_modules/` and `.git/`) into it,
  restore the original config path, restart the service, and re-run the verification above.
- Rollback: restore the backed-up plugin directory and config file; no OpenCode binary or provider config is changed.
