// @ts-check

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { MAX_TIMEOUT_SECONDS } from "./config.js";
import { BridgeError } from "./errors.js";

/** @typedef {import("./session-manager.js").SessionManager} SessionManager */
/** @typedef {import("./config.js").BridgeConfig} BridgeConfig */
/** @typedef {import("./log.js").Logger} Logger */

/**
 * Builds the MCP server that exposes the bridge's delegation tools.
 * @param {{ manager: SessionManager, config: BridgeConfig, log: Logger }} deps
 */
export function createMcpServer({ manager, config, log }) {
  const server = new McpServer({ name: "acp-mcp-bridge", version: "0.1.0" });

  server.registerTool(
    "delegate_task",
    {
      title: "Delegate a task to an ACP agent",
      description:
        "Start a new session with the configured ACP agent and run a prompt to completion. Returns the agent's final text, tool calls, stop reason, and a session id usable with continue_session. Use this to hand work to the other agent (OpenCode or Antigravity).",
      inputSchema: {
        prompt: z.string().min(1).describe("The task or question for the delegated agent."),
        cwd: z
          .string()
          .min(1)
          .optional()
          .describe("Working directory for the session; defaults to the bridge's working directory."),
        timeout_seconds: z
          .number()
          .int()
          .positive()
          .max(MAX_TIMEOUT_SECONDS)
          .optional()
          .describe("Turn timeout in seconds; defaults to the bridge's --timeout."),
      },
      annotations: { readOnlyHint: false, destructiveHint: false, openWorldHint: true },
    },
    async ({ prompt, cwd, timeout_seconds }, extra) => {
      log.info(`delegate_task (${prompt.length} chars, cwd: ${cwd ?? config.cwd})`);
      try {
        return toolResult(await manager.delegate({ prompt, cwd, timeoutSeconds: timeout_seconds, signal: extra.signal }));
      } catch (cause) {
        return toolError(cause);
      }
    },
  );

  server.registerTool(
    "continue_session",
    {
      title: "Continue a delegated session",
      description:
        "Send a follow-up prompt to a session previously started with delegate_task. The session keeps the agent's conversation context.",
      inputSchema: {
        session_id: z.string().min(1).describe("Session id returned by delegate_task or listed by list_sessions."),
        prompt: z.string().min(1).describe("The follow-up prompt."),
        timeout_seconds: z
          .number()
          .int()
          .positive()
          .max(MAX_TIMEOUT_SECONDS)
          .optional()
          .describe("Turn timeout in seconds."),
      },
      annotations: { readOnlyHint: false, destructiveHint: false, openWorldHint: true },
    },
    async ({ session_id, prompt, timeout_seconds }, extra) => {
      log.info(`continue_session ${session_id} (${prompt.length} chars)`);
      try {
        return toolResult(
          await manager.continueSession({ sessionId: session_id, prompt, timeoutSeconds: timeout_seconds, signal: extra.signal }),
        );
      } catch (cause) {
        return toolError(cause);
      }
    },
  );

  server.registerTool(
    "list_sessions",
    {
      title: "List delegated sessions",
      description:
        "List sessions started with delegate_task, with their status, turn count, last stop reason, and last answer excerpt.",
      inputSchema: {},
      annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: false },
    },
    async () => {
      try {
        return toolResult(manager.listSessions());
      } catch (cause) {
        return toolError(cause);
      }
    },
  );

  server.registerTool(
    "cancel_session",
    {
      title: "Cancel a delegated session",
      description: "Cancel the running turn of a delegated session and wait for the agent to stop.",
      inputSchema: {
        session_id: z.string().min(1).describe("Session id to cancel."),
      },
      annotations: { readOnlyHint: false, destructiveHint: true, openWorldHint: false },
    },
    async ({ session_id }) => {
      log.info(`cancel_session ${session_id}`);
      try {
        return toolResult(await manager.cancelSession(session_id));
      } catch (cause) {
        return toolError(cause);
      }
    },
  );

  log.debug(`MCP tools registered (permission mode ${config.permissionMode}, depth ${config.currentDepth}/${config.maxDepth})`);
  return server;
}

/**
 * @param {unknown} value
 * @returns {{ content: Array<{ type: "text", text: string }> }}
 */
function toolResult(value) {
  return { content: [{ type: "text", text: JSON.stringify(value, null, 2) }] };
}

/**
 * @param {unknown} cause
 * @returns {{ isError: true, content: Array<{ type: "text", text: string }> }}
 */
function toolError(cause) {
  const error = cause instanceof Error ? cause : new Error(String(cause));
  const code = error instanceof BridgeError ? error.code : "bridge_error";
  return { isError: true, content: [{ type: "text", text: JSON.stringify({ error: error.message, code }, null, 2) }] };
}