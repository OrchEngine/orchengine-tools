# Handoff: Antigravity plugin — shared instructions and shared tools

## Where things are

| Thing | Path |
| --- | --- |
| Plugin source (work here) | `/home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-antigravity-acp` |
| Branch | `work/shared-instructions-and-mcp` |
| Baseline | `5c0adf2` (`main`) |
| Current HEAD | `67c5903` |
| Live plugin dir (auto-loaded) | `/home/mororo250/.config/opencode/plugins/antigravity` |
| Old dev copy (auto-loaded) | `/home/mororo250/.config/opencode/plugins/antigravity-dev` |
| OpenCode config | `/home/mororo250/.config/opencode/opencode.json` |
| OpenCode log | `/home/mororo250/.local/share/opencode/log/opencode.log` |

## What was already implemented on the branch

### 1. AGENTS.md instructions (`fee311b`)

- `language-model/antigravity-language-model.ts` adds `readInstructions(options)`.
  - Reads `system` messages; `content` may be a string **or** an array of text parts.
  - Extracts from the first `Instructions from: ` marker up to the nearest `Today's date:` / `Here is some useful information` / `<env>` footer — this captures both global and workspace AGENTS.md blocks.
- `Request.instructions` is added in `antigravity/session.ts`.
- `session.ts` prepends the instructions to the first prompt of each CLI conversation as
  `<host-instructions>...</host-instructions>`, guarded by `Conversation.initialized`, so they are sent once per
  conversation rather than every turn.

### 2. MCP tool forwarding (`712d5d8`)

- `index.ts` imports `Mcp` from `@opencode/plugin/effect`, calls `ctx.mcp.transform(...)`, and converts each enabled
  **local** server into an ACP `McpServerStdio`: `{ name, command, args, env }`.
  Remote servers are intentionally skipped (OpenCode's remote transport/OAuth does not map cleanly to ACP `http`/`sse`).
- `AntigravitySession.make({ mcpServers })` takes a getter so transforms can update it.
- `acp-client.newSession(cwd, mcpServers)` passes the list to `connection.newSession({ cwd, mcpServers })`.

### 3. Docs (`67c5903`, `321632d`)

- `README.md` documents the forwarding behavior.
- `WORK-PLAN.md` contains the original plan; update it as tasks complete.

### 4. Debug instrumentation

Removed. No `writeFileSync` or `prompt-debug` remains. Earlier errors in the log referencing
`~/.config/opencode/plugins/antigravity/language-model/...: message.content.filter is not a function` are historical.

## Critical issue: duplicate plugin IDs

`opencode plugin list` currently shows three antigravity entries with the same ID, because global plugin directories
under `~/.config/opencode/plugins/` are auto-loaded **in addition** to the explicit config entry:

```
-                               local  /home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-antigravity-acp
opencode.provider.antigravity   local  /home/mororo250/.config/opencode/plugins/antigravity
opencode.provider.antigravity   local  /home/mororo250/.config/opencode/plugins/antigravity-dev
```

The smoke test passed, but you cannot tell which plugin served it. Fix this first.

```sh
mkdir -p /home/mororo250/.local/share/opencode/plugins-disabled
mv /home/mororo250/.config/opencode/plugins/antigravity /home/mororo250/.local/share/opencode/plugins-disabled/antigravity
mv /home/mororo250/.config/opencode/plugins/antigravity-dev /home/mororo250/.local/share/opencode/plugins-disabled/antigravity-dev
opencode service restart
```

Note: `opencode service restart` aborts the current tool/shell call, but the restart completes. Re-run the check in a
new command afterwards. Expect exactly one line:

```
opencode.provider.antigravity   local  /home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-antigravity-acp
```

## Remaining tasks

1. Disable the duplicate plugin dirs as above; verify single plugin.
2. Verify instruction forwarding:
   ```sh
   opencode run -m 'antigravity/gemini-3.8-flash#high' \
     'What repository rules apply here? Answer with the first two bullets you received.'
   ```
   The answer should reflect the global AGENTS.md identity rules (`mororo250`, no merge to main) and/or the Projects
   workspace rules. If it says no instructions were received, debug `readInstructions()` / `extractInstructions()`.
3. Verify MCP forwarding: ask the Antigravity agent to use a `zig_*` tool, e.g.
   `Use zig_workspace_symbols to find "add" in /home/mororo250/.config/opencode/plugins/antigravity/antigravity/catalog.ts`.
   It should be able to call it. If not, inspect `ctx.mcp.list()` output and the `toAcpMcpServers` mapping.
4. Check the log for new errors:
   ```sh
   grep -i 'Antigravity:' /home/mororo250/.local/share/opencode/log/opencode.log | tail -20
   ```
5. Fix any failures, commit each fix with a conventional message, and repeat verification.
6. Keep `opencode.json` pointing at `/home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-antigravity-acp` (simplest); do **not** add
   duplicate antigravity entries under `~/.config/opencode/plugins/`. Back up before any changes.
7. Do **not** push to GitHub or merge `main` without explicit approval.

## Useful probes

```sh
cd /home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-antigravity-acp
git log --oneline --decorate
git diff main..HEAD
grep -n 'writeFileSync\|prompt-debug' -r . --include='*.ts' || echo 'no debug left'
opencode plugin list
opencode models | grep '^antigravity/'
```

## Paste this into agy

```
Read AGENTS.md and HANDOFF.md in /home/mororo250/Projects/orchengine-tools/opencode-plugins/opencode-antigravity-acp.
Continue from task 1 in HANDOFF.md. Work only on branch work/shared-instructions-and-mcp, commit each task, do not push,
and do not touch the opencode-quota plugin. Verify with opencode plugin list, opencode models, and the two prompts in
HANDOFF.md before reporting done.
```
