// @ts-check

import { ClientSideConnection, ndJsonStream } from "@agentclientprotocol/sdk";
import { spawn } from "node:child_process";
import { Readable, Writable } from "node:stream";
import { BridgeError } from "./errors.js";
import { decidePermission } from "./permissions.js";
import { MAX_TIMEOUT_SECONDS } from "./config.js";
import { settledWithin } from "./timers.js";

/** @typedef {import("@agentclientprotocol/sdk").SessionUpdate} SessionUpdate */
/** @typedef {import("@agentclientprotocol/sdk").ToolCallContent} ToolCallContent */
/** @typedef {import("./config.js").PermissionMode} PermissionMode */
/** @typedef {import("./log.js").Logger} Logger */

/**
 * @typedef {object} ToolCallSummary
 * @property {string} toolCallId
 * @property {string} [title]
 * @property {string} [kind]
 * @property {string} [status]
 * @property {string} [output]
 */

/**
 * @typedef {object} TurnResult
 * @property {string} stopReason
 * @property {string} text
 * @property {ToolCallSummary[]} toolCalls
 * @property {{ inputTokens?: number, outputTokens?: number, totalTokens?: number }} [usage]
 */

/**
 * @typedef {object} AcpAgentSessionOptions
 * @property {PermissionMode} permissionMode
 * @property {string} cwd
 * @property {Logger} [log]
 */

/**
 * @typedef {object} StartOptions
 * @property {string[]} command
 * @property {string} cwd
 * @property {PermissionMode} permissionMode
 * @property {NodeJS.ProcessEnv} [env]
 * @property {Logger} [log]
 * @property {number} [timeoutMs] Startup timeout for spawn/initialize/session/new; default 30000.
 * @property {AbortSignal} [signal] Aborts startup; the child is cleaned up.
 * @property {(child: import("node:child_process").ChildProcess) => void} [onSpawn] Called synchronously right after spawn, before any handshake.
 */

const MAX_TOOL_OUTPUT_CHARS = 2000;
const CANCEL_GRACE_MS = 5000;
const EXIT_GRACE_MS = 2000;
const START_TIMEOUT_MS = 30000;

/** One ACP agent process and the session running inside it. */
export class AcpAgentSession {
  /** @type {import("node:child_process").ChildProcess} */
  child;
  /** @type {ClientSideConnection} */
  connection;
  /** @type {string} */
  acpSessionId = "";
  /** @type {string} */
  agentName = "ACP agent";
  /** @type {string} */
  agentVersion = "unknown";
  /** @type {boolean} */
  closed = false;
  /** @type {Promise<void>} */
  closedPromise;
  /** @type {Map<string, ToolCallSummary>} */
  toolCalls = new Map();
  /** @type {string[]} */
  messageParts = [];
  /** @type {AbortController | null} */
  turnController = null;
  /** @type {boolean} */
  cancelRequested = false;
  /** @type {Logger | undefined} */
  log;
  /** @type {PermissionMode} */
  permissionMode;
  /** @type {string} */
  cwd;

  /**
   * @param {import("node:child_process").ChildProcess} child
   * @param {AcpAgentSessionOptions} options
   */
  constructor(child, options) {
    this.child = child;
    this.log = options.log;
    this.permissionMode = options.permissionMode;
    this.cwd = options.cwd;
    this.closedPromise = new Promise((resolve) => {
      const done = () => {
        this.closed = true;
        resolve();
      };
      if (child.exitCode !== null || child.signalCode !== null) done();
      else {
        child.once("exit", done);
        child.once("close", done);
        child.once("error", done);
      }
    });

    const stdin = child.stdin;
    const stdout = child.stdout;
    if (!stdin || !stdout) throw new BridgeError("ACP target did not expose stdio pipes", { code: "spawn_failed" });
    this.connection = new ClientSideConnection(
      () => ({
        sessionUpdate: (params) => {
          this.handleUpdate(params.update);
        },
        requestPermission: (params) =>
          decidePermission(this.permissionMode, params, { cwd: this.cwd, log: this.log }),
      }),
      ndJsonStream(
        /** @type {WritableStream<Uint8Array>} */ (Writable.toWeb(stdin)),
        /** @type {ReadableStream<Uint8Array>} */ (Readable.toWeb(stdout)),
      ),
    );
  }

  /**
   * Spawns the ACP agent, initializes the connection, and opens a session.
   * @param {StartOptions} options
   * @returns {Promise<AcpAgentSession>}
   */
  static async start(options) {
    const { command, cwd, permissionMode, env, log, signal } = options;
    if (command.length === 0) throw new BridgeError("Empty ACP target command", { code: "usage" });
    if (signal?.aborted) throw new BridgeError("Delegated turn was cancelled", { code: "cancelled" });
    const startupTimeout = options.timeoutMs ?? START_TIMEOUT_MS;
    if (!Number.isFinite(startupTimeout) || startupTimeout < 0 || startupTimeout > 2147483647) {
      throw new BridgeError(`Invalid startup timeout: ${startupTimeout}`, { code: "usage" });
    }
    const child = spawn(command[0], command.slice(1), {
      stdio: ["pipe", "pipe", "pipe"],
      cwd,
      env,
    });
    child.stderr?.on("data", (chunk) => log?.debug(`target stderr: ${String(chunk).trimEnd()}`));
    // Registered synchronously so a shutdown during the handshake can find
    // and terminate this child (see SessionManager.closeAll).
    options.onSpawn?.(child);
    const timeoutMs = startupTimeout;
    try {
      await startupCall(
        new Promise((resolve, reject) => {
          child.once("spawn", resolve);
          child.once("error", reject);
        }),
        timeoutMs,
        "spawn",
        undefined,
        signal,
      );
    } catch (cause) {
      child.kill("SIGKILL");
      if (cause instanceof BridgeError && cause.code === "cancelled") throw cause;
      throw new BridgeError("Could not start the ACP session", { cause, code: "acp_start_failed" });
    }

    const session = new AcpAgentSession(child, { permissionMode, cwd, log });
    try {
      const initialize = await startupCall(
        session.connection.initialize({
          protocolVersion: 1,
          clientCapabilities: { fs: { readTextFile: false, writeTextFile: false } },
          clientInfo: { name: "acp-mcp-bridge", version: "0.1.0" },
        }),
        timeoutMs,
        "initialize",
        session,
        signal,
      );
      session.agentName = initialize.agentInfo?.name ?? "ACP agent";
      session.agentVersion = initialize.agentInfo?.version ?? "unknown";
      const newSession = await startupCall(session.connection.newSession({ cwd, mcpServers: [] }), timeoutMs, "session/new", session, signal);
      session.acpSessionId = newSession.sessionId;
      log?.info(`started ${session.agentName} ${session.agentVersion} session ${newSession.sessionId}`);
      return session;
    } catch (cause) {
      await session.close();
      if (cause instanceof BridgeError && cause.code === "cancelled") throw cause;
      throw new BridgeError("Could not start the ACP session", { cause, code: "acp_start_failed" });
    }
  }

  /**
   * Runs one prompt turn and returns what the agent said and did.
   * @param {string} prompt
   * @param {{ timeoutSeconds: number, signal?: AbortSignal }} options
   * @returns {Promise<TurnResult>}
   */
  async prompt(prompt, options) {
    if (this.closed) throw new BridgeError("ACP session is closed", { code: "session_closed" });
    if (this.turnController) throw new BridgeError("ACP session is already running a turn", { code: "session_busy" });
    if (options.signal?.aborted) throw new BridgeError("Delegated turn was cancelled", { code: "cancelled" });
    if (
      !Number.isFinite(options.timeoutSeconds) ||
      options.timeoutSeconds < 1 ||
      options.timeoutSeconds > MAX_TIMEOUT_SECONDS
    ) {
      throw new BridgeError(`Invalid turn timeout: ${options.timeoutSeconds}s (max ${MAX_TIMEOUT_SECONDS}s)`, { code: "usage" });
    }

    this.messageParts = [];
    this.toolCalls.clear();
    this.cancelRequested = false;
    const controller = new AbortController();
    this.turnController = controller;

    /** @type {BridgeError | null} */
    let abortError = null;
    /** @type {() => void} */
    let notifyAbort = () => {};
    const aborted = new Promise((resolve) => {
      notifyAbort = () => resolve(undefined);
    });
    const onAbort = () => {
      const cancelled = this.cancelRequested || options.signal?.aborted === true;
      abortError = new BridgeError(
        cancelled ? "Delegated turn was cancelled" : `Delegated turn timed out after ${options.timeoutSeconds}s`,
        { code: cancelled ? "cancelled" : "timeout" },
      );
      void this.connection.cancel({ sessionId: this.acpSessionId }).catch(() => {});
      notifyAbort();
    };
    controller.signal.addEventListener("abort", onAbort, { once: true });
    // A host-side cancellation (e.g. the MCP client's abort signal) drives
    // the same session/cancel path as cancel_session and the turn timeout.
    const onSignalAbort = () => controller.abort();
    options.signal?.addEventListener("abort", onSignalAbort, { once: true });
    const timer = setTimeout(() => controller.abort(), options.timeoutSeconds * 1000);

    const promptPromise = this.connection.prompt({
      sessionId: this.acpSessionId,
      prompt: [{ type: "text", text: prompt }],
    });
    // The race below can settle first; keep a later rejection from going unhandled.
    void promptPromise.catch(() => {});

    try {
      const outcome = await Promise.race([
        promptPromise.then((response) => /** @type {const} */ ({ kind: "response", response })),
        aborted.then(() => /** @type {const} */ ({ kind: "aborted" })),
        this.closedPromise.then(() => /** @type {const} */ ({ kind: "exited" })),
      ]);

      if (outcome.kind !== "response") {
        const error =
          outcome.kind === "aborted"
            ? abortError ?? new BridgeError("Delegated turn was aborted", { code: "cancelled" })
            : new BridgeError("ACP agent exited during the turn", { code: "agent_exited" });
        // Give the agent a moment to settle the turn after session/cancel.
        // When the agent already exited there is nothing left to settle.
        if (outcome.kind === "aborted") {
          const settled = await settledWithin(promptPromise, CANCEL_GRACE_MS);
          if (!settled || error.code === "timeout") this.kill();
        }
        throw error;
      }

      const response = outcome.response;
      return {
        stopReason: response.stopReason,
        text: this.messageParts.join(""),
        toolCalls: [...this.toolCalls.values()],
        ...(response.usage
          ? {
              usage: {
                inputTokens: response.usage.inputTokens,
                outputTokens: response.usage.outputTokens,
                totalTokens: response.usage.totalTokens,
              },
            }
          : {}),
      };
    } finally {
      clearTimeout(timer);
      controller.signal.removeEventListener("abort", onAbort);
      options.signal?.removeEventListener("abort", onSignalAbort);
      this.turnController = null;
    }
  }

  /** Asks the agent to stop the running turn. */
  async cancel() {
    this.cancelRequested = true;
    if (this.turnController && !this.turnController.signal.aborted) {
      this.turnController.abort();
      return;
    }
    if (!this.closed) await this.connection.cancel({ sessionId: this.acpSessionId }).catch(() => {});
  }

  /** Sends SIGTERM, escalating to SIGKILL when the process does not exit. */
  kill() {
    if (this.closed) return;
    this.child.kill("SIGTERM");
    const timer = setTimeout(() => {
      if (!this.closed) this.child.kill("SIGKILL");
    }, EXIT_GRACE_MS);
    timer.unref?.();
    void this.closedPromise.then(() => clearTimeout(timer));
  }

  /** Ends the session and waits for the process to exit. */
  async close() {
    if (this.closed) return;
    try {
      this.child.stdin?.end();
    } catch {
      // The pipe may already be gone.
    }
    this.child.kill("SIGTERM");
    const exited = await settledWithin(this.closedPromise, EXIT_GRACE_MS);
    if (!exited) {
      this.child.kill("SIGKILL");
      await settledWithin(this.closedPromise, EXIT_GRACE_MS);
    }
  }

  /** @param {SessionUpdate} update */
  handleUpdate(update) {
    switch (update.sessionUpdate) {
      case "agent_message_chunk": {
        const text = textOf(update.content);
        if (text) this.messageParts.push(text);
        break;
      }
      case "agent_thought_chunk": {
        const text = textOf(update.content);
        if (text) this.log?.debug(`thought: ${text.trimEnd()}`);
        break;
      }
      case "tool_call":
        this.mergeToolCall({
          toolCallId: update.toolCallId,
          title: update.title ?? undefined,
          kind: update.kind ?? undefined,
          status: update.status ?? undefined,
          output: extractToolOutput(update.content, update.rawOutput),
        });
        break;
      case "tool_call_update":
        this.mergeToolCall({
          toolCallId: update.toolCallId,
          title: update.title ?? undefined,
          kind: update.kind ?? undefined,
          status: update.status ?? undefined,
          output: extractToolOutput(update.content, update.rawOutput),
        });
        break;
      default:
        break;
    }
  }

  /**
   * @param {ToolCallSummary} update
   */
  mergeToolCall(update) {
    const existing = this.toolCalls.get(update.toolCallId) ?? { toolCallId: update.toolCallId };
    if (update.title !== undefined) existing.title = update.title;
    if (update.kind !== undefined) existing.kind = update.kind;
    if (update.status !== undefined) existing.status = update.status;
    if (update.output !== undefined) existing.output = update.output;
    this.toolCalls.set(update.toolCallId, existing);
  }
}

/**
 * Races a startup handshake call against the startup timeout (and, when a
 * session exists, against the agent exiting). The timer is always cleared.
 * @template T
 * @param {Promise<T>} promise
 * @param {number} timeoutMs
 * @param {string} label
 * @param {AcpAgentSession} [session]
 * @param {AbortSignal} [signal]
 * @returns {Promise<T>}
 */
async function startupCall(promise, timeoutMs, label, session, signal) {
  // Losers of the race below must not surface as unhandled rejections.
  void promise.catch(() => {});
  if (signal?.aborted) throw new BridgeError("Delegated turn was cancelled", { code: "cancelled" });
  /** @type {NodeJS.Timeout | undefined} */
  let timer;
  const timedOut = new Promise((_resolve, reject) => {
    timer = setTimeout(
      () => reject(new BridgeError(`ACP agent did not answer ${label} within ${timeoutMs / 1000}s`, { code: "acp_start_timeout" })),
      timeoutMs,
    );
  });
  void timedOut.catch(() => {});
  /** @type {Array<Promise<T>>} */
  const racers = [promise, timedOut];
  /** @type {(() => void) | undefined} */
  let onSignalAbort;
  if (signal) {
    const aborted = new Promise((_resolve, reject) => {
      onSignalAbort = () => reject(new BridgeError("Delegated turn was cancelled", { code: "cancelled" }));
      signal.addEventListener("abort", onSignalAbort, { once: true });
    });
    void aborted.catch(() => {});
    racers.push(aborted);
  }
  if (session) {
    const exited = session.closedPromise.then(() => {
      throw new BridgeError(`ACP agent exited during ${label}`, { code: "agent_exited" });
    });
    void exited.catch(() => {});
    racers.push(exited);
  }
  try {
    return await Promise.race(racers);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
    if (signal && onSignalAbort) signal.removeEventListener("abort", onSignalAbort);
  }
}

/**
 * @param {import("@agentclientprotocol/sdk").ContentBlock} content
 * @returns {string | undefined}
 */
function textOf(content) {
  return content.type === "text" ? content.text : undefined;
}

/**
 * @param {readonly ToolCallContent[] | null | undefined} content
 * @param {unknown} rawOutput
 * @returns {string | undefined}
 */
function extractToolOutput(content, rawOutput) {
  /** @type {string[]} */
  const parts = [];
  if (Array.isArray(content)) {
    for (const item of content) {
      if (item.type === "content" && item.content.type === "text" && item.content.text.length > 0) {
        parts.push(item.content.text);
      } else if (item.type === "diff") {
        parts.push(`diff ${item.path}`);
      } else if (item.type === "terminal") {
        parts.push(`terminal ${item.terminalId}`);
      }
    }
  }
  if (parts.length === 0 && rawOutput !== undefined && rawOutput !== null) {
    if (typeof rawOutput === "string") parts.push(rawOutput);
    else {
      try {
        parts.push(JSON.stringify(rawOutput));
      } catch {
        parts.push(String(rawOutput));
      }
    }
  }
  const joined = parts.join("\n").trim();
  if (joined.length === 0) return undefined;
  return joined.length > MAX_TOOL_OUTPUT_CHARS ? `${joined.slice(0, MAX_TOOL_OUTPUT_CHARS)}...` : joined;
}

