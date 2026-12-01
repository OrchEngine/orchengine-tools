# Instructions for working in this repository

You are continuing work on a standalone OpenCode V2 plugin that exposes the Google Antigravity CLI (`agy`) as an
`antigravity` provider. The goal of the current branch is to make Antigravity sessions use the same `AGENTS.md`
instructions and the same MCP tools as normal OpenCode sessions.

## Ground rules

- Work only on branch `work/shared-instructions-and-mcp`. `main` is the import baseline.
- Use git identity `mororo250 <mororo250@users.noreply.github.com>` (already configured locally).
- Commit each task separately. **Do not push** and **do not merge into `main`** without explicit approval.
- Do not modify the quota plugin at
  `/home/mororo250/.config/opencode/plugins/opencode-quota` — the user likes its current state.
- Never drive `agy -p` (print mode); this project only uses `agy acp`, per Google's terms and PR #65489.
- `node_modules/` is gitignored. The ACP SDK and zod are vendored under `vendor/` because OpenCode's plugin loader
  cannot resolve bare npm imports from nested plugin files. Keep imports relative to `vendor/`.
- The provider package is a local `file://` factory (`provider-factory.mjs`) so OpenCode does not try to install a
  nonexistent `@opencode/antigravity` package from npm. Do not change that back.

## Current state (verified)

- Staging repo: `/home/mororo250/.local/src/opencode-antigravity-acp`
- HEAD: `67c5903` on `work/shared-instructions-and-mcp`; baseline `5c0adf2` on `main`.
- Already done on the branch:
  - `fee311b` forwards OpenCode `Instructions from:` AGENTS.md blocks to `agy`, once per CLI conversation.
  - `712d5d8` forwards enabled local MCP servers into ACP `session/new`.
  - `67c5903` documents both changes.
- The temporary prompt-debug instrumentation has been removed (no `writeFileSync` / `prompt-debug` left).
- A smoke test passes: `opencode run -m 'antigravity/gemini-3.8-flash#high' 'Reply exactly WORKING'` → `WORKING`.

## Blocking issue to fix first

Three plugins with the same ID (`opencode.provider.antigravity`) are loading at once:

1. `/home/mororo250/.local/src/opencode-antigravity-acp` (explicit entry in `opencode.json` — keep this one)
2. `/home/mororo250/.config/opencode/plugins/antigravity` (auto-loaded from the global plugins directory)
3. `/home/mororo250/.config/opencode/plugins/antigravity-dev` (auto-loaded, older dev copy)

`opencode plugin list` shows this; one row has an empty ID. Verification is meaningless until only one remains.
Move entries 2 and 3 **out of** `~/.config/opencode/plugins/` into a backup directory, then restart the service and
confirm exactly one antigravity plugin is listed, sourced from this repo.

See `HANDOFF.md` for exact commands, remaining tasks, verification steps, and promotion/rollback.

## Working loop

1. Read `HANDOFF.md` and `WORK-PLAN.md`.
2. Do the next task in this repo, commit it.
3. If plugin code changed, restart the OpenCode service so nested modules reload.
4. Verify; if something fails, fix and commit again.
5. Do not promote to the live plugin directory until verification passes.
