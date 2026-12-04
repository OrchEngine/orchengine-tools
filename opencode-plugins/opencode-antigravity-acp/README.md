# OpenCode Antigravity ACP plugin

Standalone OpenCode V2 plugin port of [anomalyco/opencode#65489](https://github.com/anomalyco/opencode/pull/65489)
(`feat(core): add the Google Antigravity provider`, commit `4df3ace`).

Upstream ships this as a built-in core provider. This directory keeps the same implementation but loads it as a
normal plugin, so the stock `opencode` binary stays untouched.

## Changes from upstream

- `index.ts`: replaced core-only imports (`Environment`, `Location`, `which`, `PluginInternal`) with public plugin
  APIs plus a local `PATH` check; added a default export so the plugin loader can load the directory.
- `provider.ts`: `Provider.aisdk(PACKAGE)` → literal `aisdk:@opencode/antigravity`.
- `antigravity/catalog.ts`: `Model`/`Provider` now come from `@opencode/plugin/effect`.
- `language-model/antigravity-language-model.ts`: replaced `Provider.ID.antigravity` with a local string ID.
- `antigravity/session.ts`: dynamic `#antigravity-acp` import replaced with a relative import.
- `antigravity/acp-client.ts`: imports the vendored ACP SDK instead of a bare npm specifier (OpenCode's plugin
  loader cannot resolve plugin `node_modules` dependencies from nested source files).
- `vendor/agentclientprotocol-sdk/` and `vendor/zod/`: vendored copies of `@agentclientprotocol/sdk@1.6.0` and its
  `zod@4.6.7` dependency, with bare imports rewritten to relative paths.
- `provider.ts` / `aisdk.ts`: the provider package points at `provider-factory.mjs` via `file://` so OpenCode's
  built-in dynamic AISDK plugin does not try to install a nonexistent `@opencode/antigravity` from npm; the plugin's
  scoped `sdk` hook then replaces that placeholder with the real language model.

Everything else is copied verbatim from the PR head.

## Requirements

- `agy` on `PATH` (installed at `~/.local/bin/agy`), signed in once with `agy`.
- OpenCode V2 with the Effect plugin API (`@opencode/plugin` 2.2.2+).

## Behavior

The provider ID is `antigravity`; models and effort variants come from the signed-in account. It drives `agy acp`,
never `agy -p`. To point at a different CLI, set `OPENCODE_ANTIGRAVITY_PATH` on the OpenCode server.

- **Shared host instructions:** On the first turn of each CLI conversation, `Instructions from:` blocks (such as global
  `~/.config/opencode/AGENTS.md` and workspace `AGENTS.md`) are extracted from OpenCode's system prompt and prepended
  in `<host-instructions>` tags without forwarding OpenCode's tool-specific harness prompt.
- **Shared local MCP servers:** Enabled `local` MCP servers configured in OpenCode (read via `ctx.mcp.transform`) are
  forwarded as ACP stdio `mcpServers` when opening a new CLI session. Remote MCP servers are skipped because OpenCode's
  remote config does not distinguish ACP `http` vs `sse` transports or map OAuth settings.
- **Seamless conversation handoff & `/compact` reset:** When switching into `antigravity/*` from another OpenCode
  model, returning to `antigravity/*` after intervening turns on another model, or resuming when an ACP session
  cannot be resumed, the current OpenCode prompt context is forwarded in `<conversation-history>` tags (only unseen
  intervening turns are sent on round-trips, with tool call/result payloads bounded).
  When `/compact` or rewind shrinks/replaces OpenCode's history, the old ACP session is closed and a fresh ACP session
  is opened with the compacted context so Antigravity frees its context window.
- **Native ACP session resume:** OpenCode session IDs are mapped to ACP session IDs in plugin storage so turns after a
  service restart attempt `session/resume` before falling back to `<conversation-history>` seeding.
- **Tool output fidelity:** ACP `tool_call` / `tool_call_update` text, diff, and raw outputs are captured (bounded to
  2,000 chars) on provider-executed `tool-result` parts so switching from Antigravity to another OpenCode model retains
  what tools returned.
- **Agent questions:** ACP form elicitation (the CLI's `ask_question`) is shown through OpenCode's own `question`
  tool, so the answer is validated, recorded, and returned to the agent. Form elicitation is only advertised when the
  plugin can show a question; otherwise `agy` falls back to a plain `ask_question` tool call.
- **Switching away from Antigravity:** Antigravity runs its own tool loop, so its calls are stored as
  provider-executed parts. Those parts are not portable to other protocols, so a request that targets another provider
  replaces each pair with a short text note. The stored history is untouched, so switching back keeps the full record.
- **Image & file attachments:** File parts on the current user turn (images, audio, URLs, and binary attachments) are
  mapped to ACP `ContentBlock`s alongside the prompt text.
- **Agent mode awareness:** When OpenCode runs in `plan` mode (or switches between `plan` and execution agents), a brief
  `<host-agent>` hint informs `agy` of the active mode.
- **Antigravity slash commands:** Commands advertised via ACP `available_commands_update` are cached and registered in
  OpenCode as `/agy-<name>`.

Reload after sign-in by touching `index.ts`; OpenCode watches plugin files and reloads them automatically.
