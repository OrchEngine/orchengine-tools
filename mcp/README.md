# MCP servers

MCP (Model Context Protocol) servers that run alongside the other tooling in
this repository.

- [`acp-mcp-bridge/`](acp-mcp-bridge/README.md) - exposes any ACP agent
  (`opencode acp`, `agy acp`, ...) as MCP delegation tools:
  `delegate_task`, `continue_session`, `list_sessions`, `cancel_session`.