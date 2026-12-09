# acp-mcp-bridge

Exposes an [ACP](https://agentclientprotocol.com) agent as MCP tools so one agent
can delegate work to another. It drives `opencode acp`, `agy acp`, or any other
ACP stdio server, and speaks MCP over stdio to its host.

Two preset entry points are installed:

| Binary | ACP target |
| :--- | :--- |
| `opencode-mcp` | `opencode acp` |
| `antigravity-mcp` | `agy acp` |
| `acp-mcp-bridge` | whatever `--target` says |

## How it fits together

```text
Antigravity -> OpenCode:   Antigravity (MCP client) -> opencode-mcp -> opencode acp
OpenCode -> Antigravity:   OpenCode (MCP client)    -> antigravity-mcp -> agy acp
```

Every delegated session gets its own ACP agent process. A finished session stays
alive so `continue_session` can send follow-ups; `cancel_session` stops a turn
in flight.

## MCP tools

| Tool | Purpose | Parameters |
| :--- | :--- | :--- |
| `delegate_task` | Start a session and run a prompt to completion | `prompt`, `cwd?`, `timeout_seconds?` |
| `continue_session` | Send a follow-up to an existing session | `session_id`, `prompt`, `timeout_seconds?` |
| `list_sessions` | List sessions, status, turns, last stop reason | none |
| `cancel_session` | Cancel the running turn and wait for the agent to stop | `session_id` |

`delegate_task` and `continue_session` return the agent's final text, tool-call
summaries, `stopReason`, optional usage, and the `session_id`.

## Install

```bash
cd mcp/acp-mcp-bridge
npm install
npm link          # puts opencode-mcp, antigravity-mcp and acp-mcp-bridge on PATH
```

## Direction A: Antigravity delegates to OpenCode

```bash
agy mcp add opencode-subagent opencode-mcp
# non-default permission mode:
agy mcp add opencode-subagent opencode-mcp -- --permission-mode workspace
agy mcp list
```

## Direction B: OpenCode delegates to Antigravity

```bash
opencode mcp add antigravity-subagent -- antigravity-mcp
# global config instead of the project config:
opencode mcp add --global antigravity-subagent -- antigravity-mcp
opencode mcp list
```

Any other ACP agent:

```bash
opencode mcp add my-agent -- acp-mcp-bridge --target "my-agent acp"
```

## Permission modes

| Mode | Behavior |
| :--- | :--- |
| `read-only` (default) | Approves `read`, `search`, `think`. Rejects writes, shell execution, fetch, and unknown kinds. |
| `workspace` | Approves everything inside the session `cwd`; rejects paths outside it and commands that reach outside it. Best effort, not a sandbox. |
| `auto` | Approves every permission request. Only for trusted local workflows. |

## Recursion guard

The bridge exports `ACP_BRIDGE_DEPTH` (incremented for each spawned agent) and
`ACP_BRIDGE_MAX_DEPTH`. With the default `--max-depth 1`, a bridge at depth 0 may
delegate once, and the nested bridge refuses to delegate again, so
Antigravity -> OpenCode -> Antigravity cannot loop forever.

## CLI options

```text
--target <command>          ACP agent command line, e.g. "opencode acp"
--permission-mode <mode>    read-only (default), workspace, auto
--max-depth <n>             Maximum delegation depth (default 1)
--timeout <seconds>         Default turn timeout (default 300)
--cwd <path>                Default working directory for sessions
--log-level <level>         debug, info (default), warn, error
-h, --help                  Show help
-v, --version               Show version
```

Environment equivalents: `ACP_BRIDGE_TARGET`, `ACP_BRIDGE_PERMISSION_MODE`,
`ACP_BRIDGE_MAX_DEPTH`, `ACP_BRIDGE_DEPTH`, `ACP_BRIDGE_TIMEOUT_SECONDS`,
`ACP_BRIDGE_CWD`, `ACP_BRIDGE_LOG_LEVEL`.

stdout is reserved for MCP JSON-RPC; logs and ACP target stderr go to stderr.

## Development

```bash
npm test           # node --test test/*.test.js
npm run test:bun   # same tests under bun, when bun is available
npm run typecheck  # tsc -p . (JavaScript checked through JSDoc)
```

The tests use `test/fixtures/fake-acp-agent.js`, a tiny ACP agent that echoes
prompts, asks for permission, and can hang until cancelled.

To smoke-test the real agents end to end:

```bash
node scripts/smoke.mjs "agy acp"
node scripts/smoke.mjs "opencode acp"
```