// @ts-check

import { randomUUID } from "node:crypto";
import { AcpAgentSession } from "./acp-client.js";
import { BridgeError } from "./errors.js";
import { splitCommand } from "./config.js";
import { settledWithin } from "./timers.js";

/** @typedef {import("./config.js").BridgeConfig} BridgeConfig */
/** @typedef {import("./log.js").Logger} Logger */
/** @typedef {import("./acp-client.js").TurnResult} TurnResult */

/**
 * @typedef {object} SessionRecord
 * @property {string} id
 * @property {string} cwd
 * @property {"busy" | "idle" | "cancelled" | "failed" | "closed"} status
 * @property {number} createdAt
 * @property {number} lastActiveAt
 * @property {number} turns
 * @property {string} agent
 * @property {TurnResult} [lastResult]
 * @property {string} [error]
 * @property {AcpAgentSession} agentSession
 * @property {Promise<unknown>} [activeTurn]
 */

const MAX_RETAINED_SESSIONS = 32;
const CANCEL_GRACE_MS = 5000;
const EXIT_GRACE_MS = 2000;

/** Owns delegated ACP sessions and the recursion guard. */
export class SessionManager {
  /** @type {Map<string, SessionRecord>} */
  sessions = new Map();
  /** Workers whose ACP handshake has not finished; closeAll must still reach them. @type {Set<import("node:child_process").ChildProcess>} */
  startingChildren = new Set();
  /** @type {boolean} */
  closing = false;
  /** @type {BridgeConfig} */
  config;
  /** @type {Logger} */
  log;

  /**
   * @param {BridgeConfig} config
   * @param {Logger} log
   */
  constructor(config, log) {
    this.config = config;
    this.log = log;
  }

  /** False when this bridge is already at the delegation depth limit. */
  get canDelegate() {
    return this.config.currentDepth < this.config.maxDepth;
  }

  /**
   * Starts a new delegated session and runs one turn.
   * @param {{ prompt: string, cwd?: string, timeoutSeconds?: number, signal?: AbortSignal }} request
   */
  async delegate(request) {
    if (this.closing) throw new BridgeError("Bridge is shutting down", { code: "shutting_down" });
    if (request.signal?.aborted) throw new BridgeError("Delegated turn was cancelled", { code: "cancelled" });
    if (!this.canDelegate) {
      throw new BridgeError(
        `Delegation depth limit reached (depth ${this.config.currentDepth}, max ${this.config.maxDepth}); refusing to spawn another agent`,
        { code: "max_depth" },
      );
    }
    const cwd = request.cwd ?? this.config.cwd;
    /** @type {import("node:child_process").ChildProcess | undefined} */
    let startingChild;
    const agentSession = await AcpAgentSession.start({
      command: splitCommand(this.config.target),
      cwd,
      permissionMode: this.config.permissionMode,
      signal: request.signal,
      onSpawn: (child) => {
        startingChild = child;
        this.startingChildren.add(child);
        child.once("close", () => this.startingChildren.delete(child));
      },
      env: {
        ...process.env,
        ACP_BRIDGE_DEPTH: String(this.config.currentDepth + 1),
        ACP_BRIDGE_MAX_DEPTH: String(this.config.maxDepth),
      },
      log: this.log,
    });
    if (startingChild) this.startingChildren.delete(startingChild);
    if (this.closing) {
      await agentSession.close();
      throw new BridgeError("Bridge is shutting down", { code: "shutting_down" });
    }
    /** @type {SessionRecord} */
    const record = {
      id: randomUUID(),
      cwd,
      status: "busy",
      createdAt: Date.now(),
      lastActiveAt: Date.now(),
      turns: 0,
      agent: agentSession.agentName,
      agentSession,
    };
    this.sessions.set(record.id, record);
    this.log.info(`delegated session ${record.id} to ${record.agent} in ${cwd}`);
    this.evictIfNeeded();
    const result = await this.runTurn(record, request.prompt, request.timeoutSeconds, request.signal);
    return { session_id: record.id, agent: record.agent, ...result };
  }

  /**
   * Sends a follow-up prompt to an existing session.
   * @param {{ sessionId: string, prompt: string, timeoutSeconds?: number, signal?: AbortSignal }} request
   */
  async continueSession(request) {
    if (this.closing) throw new BridgeError("Bridge is shutting down", { code: "shutting_down" });
    const record = this.get(request.sessionId);
    if (record.status === "busy") throw new BridgeError(`Session ${record.id} is busy`, { code: "session_busy" });
    if (record.status === "failed" || record.status === "closed" || record.agentSession.closed) {
      record.status = "closed";
      throw new BridgeError(`Session ${record.id} is ${record.status}`, { code: "session_closed" });
    }
    const result = await this.runTurn(record, request.prompt, request.timeoutSeconds, request.signal);
    return { session_id: record.id, agent: record.agent, ...result };
  }

  /**
   * Cancels the running turn of a session.
   * @param {string} sessionId
   */
  async cancelSession(sessionId) {
    const record = this.get(sessionId);
    if (record.status !== "busy") {
      return { session_id: sessionId, cancelled: false, status: record.status };
    }
    await record.agentSession.cancel();
    const active = record.activeTurn;
    if (active) {
      const settled = await settledWithin(/** @type {Promise<unknown>} */ (active), CANCEL_GRACE_MS);
      if (!settled) {
        this.log.warn(`session ${sessionId} did not stop after cancel; killing it`);
        record.agentSession.kill();
      }
    }
    await Promise.resolve();
    return { session_id: sessionId, cancelled: true, status: record.status };
  }

  /** Lists retained sessions, newest activity last. */
  listSessions() {
    return [...this.sessions.values()].map((record) => ({
      session_id: record.id,
      agent: record.agent,
      cwd: record.cwd,
      status: record.status,
      turns: record.turns,
      created_at: new Date(record.createdAt).toISOString(),
      last_active_at: new Date(record.lastActiveAt).toISOString(),
      last_stop_reason: record.lastResult?.stopReason,
      last_text: record.lastResult ? truncate(record.lastResult.text, 500) : undefined,
      error: record.error,
    }));
  }

  /** Closes every delegated agent process, including ones still starting. */
  async closeAll() {
    this.closing = true;
    const records = [...this.sessions.values()];
    this.sessions.clear();
    const starting = [...this.startingChildren];
    const startingWaits = starting.map(async (child) => {
      child.kill("SIGTERM");
      if (!(await settledWithin(childClosed(child), EXIT_GRACE_MS))) {
        child.kill("SIGKILL");
        await settledWithin(childClosed(child), EXIT_GRACE_MS);
      }
    });
    await Promise.allSettled([
      ...records.map((record) => record.agentSession.close()),
      ...startingWaits,
    ]);
  }

  /**
   * @param {SessionRecord} record
   * @param {string} prompt
   * @param {number | undefined} timeoutSeconds
   * @param {AbortSignal} [signal]
   * @returns {Promise<TurnResult>}
   */
  async runTurn(record, prompt, timeoutSeconds, signal) {
    record.status = "busy";
    record.error = undefined;
    const turn = record.agentSession.prompt(prompt, {
      timeoutSeconds: timeoutSeconds ?? this.config.timeoutSeconds,
      signal,
    });
    record.activeTurn = turn;
    try {
      const result = await turn;
      record.status = "idle";
      record.turns += 1;
      record.lastResult = result;
      record.lastActiveAt = Date.now();
      this.log.info(`session ${record.id} finished (${result.stopReason}, ${result.text.length} chars)`);
      return result;
    } catch (cause) {
      const error = cause instanceof Error ? cause : new Error(String(cause));
      const code = error instanceof BridgeError ? error.code : "bridge_error";
      record.status = code === "cancelled" ? "cancelled" : "failed";
      record.error = error.message;
      record.lastActiveAt = Date.now();
      this.log.warn(`session ${record.id} ${record.status}: ${error.message}`);
      if (code !== "cancelled") await record.agentSession.close().catch(() => {});
      throw error;
    } finally {
      record.activeTurn = undefined;
    }
  }

  /**
   * @param {string} sessionId
   * @returns {SessionRecord}
   */
  get(sessionId) {
    const record = this.sessions.get(sessionId);
    if (!record) throw new BridgeError(`Unknown session: ${sessionId}`, { code: "unknown_session" });
    return record;
  }

  /** Drops the oldest finished session once the retention cap is reached. */
  evictIfNeeded() {
    while (this.sessions.size > MAX_RETAINED_SESSIONS) {
      const victim = [...this.sessions.values()].find((record) => record.status !== "busy");
      if (!victim) return;
      this.sessions.delete(victim.id);
      void victim.agentSession.close().catch(() => {});
    }
  }
}

/**
 * @param {import("node:child_process").ChildProcess} child
 * @returns {Promise<void>}
 */
function childClosed(child) {
  if (child.exitCode !== null || child.signalCode !== null) return Promise.resolve();
  return new Promise((resolve) => {
    child.once("close", () => resolve());
    child.once("error", () => resolve());
  });
}

/**
 * @param {string} text
 * @param {number} limit
 */
function truncate(text, limit) {
  return text.length > limit ? `${text.slice(0, limit)}...` : text;
}

