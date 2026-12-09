#!/usr/bin/env node
// @ts-check
// A minimal ACP agent used by the bridge tests. It echoes prompts, can ask for
// permission, and can hang until cancelled.

import { createInterface } from "node:readline";

/** @typedef {{ id: number, resolve: (result: unknown) => void }} Pending */

/** @type {Map<number, Pending>} */
const pending = new Map();
/** @type {Map<string, { cancelled: boolean, resolvePrompt?: (value: { stopReason: string }) => void }>} */
const sessions = new Map();
let nextRequestId = 100;
let nextSession = 0;

/**
 * @param {unknown} message
 */
function send(message) {
  process.stdout.write(`${JSON.stringify(message)}\n`);
}

/**
 * @param {number | string} id
 * @param {unknown} result
 */
function respond(id, result) {
  send({ jsonrpc: "2.0", id, result });
}

/**
 * @param {string} method
 * @param {unknown} params
 */
function notify(method, params) {
  send({ jsonrpc: "2.0", method, params });
}

/**
 * @param {string} method
 * @param {unknown} params
 * @returns {Promise<unknown>}
 */
function request(method, params) {
  const id = nextRequestId++;
  send({ jsonrpc: "2.0", id, method, params });
  return new Promise((resolve) => pending.set(id, { id, resolve }));
}

/**
 * @param {unknown} update
 * @param {string} sessionId
 */
function sessionUpdate(update, sessionId) {
  notify("session/update", { sessionId, update });
}

const input = createInterface({ input: process.stdin });
input.on("line", (line) => {
  if (!line.trim()) return;
  /** @type {any} */
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    return;
  }
  if (message.id !== undefined && message.method === undefined) {
    const waiting = pending.get(message.id);
    if (waiting) {
      pending.delete(message.id);
      waiting.resolve(message.result);
    }
    return;
  }
  switch (message.method) {
    case "initialize":
      respond(message.id, {
        protocolVersion: 1,
        agentInfo: { name: "Fake Agent", version: "0.0.1" },
        agentCapabilities: {
          loadSession: false,
          promptCapabilities: { image: false, audio: false, embeddedContext: false },
        },
      });
      return;
    case "session/new": {
      nextSession += 1;
      const sessionId = `fake-session-${nextSession}`;
      sessions.set(sessionId, { cancelled: false });
      respond(message.id, { sessionId });
      return;
    }
    case "session/cancel": {
      const session = sessions.get(message.params?.sessionId);
      if (session) {
        session.cancelled = true;
        session.resolvePrompt?.({ stopReason: "cancelled" });
        session.resolvePrompt = undefined;
      }
      return;
    }
    case "session/prompt": {
      void handlePrompt(message);
      return;
    }
    default:
      if (message.id !== undefined) respond(message.id, {});
  }
});

/**
 * @param {any} message
 */
async function handlePrompt(message) {
  const { sessionId, prompt } = message.params;
  const text = (Array.isArray(prompt) ? prompt : [])
    .filter((/** @type {any} */ block) => block.type === "text")
    .map((/** @type {any} */ block) => block.text)
    .join("\n");
  const session = sessions.get(sessionId) ?? { cancelled: false };
  sessions.set(sessionId, session);
  session.cancelled = false;

  sessionUpdate({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: `echo: ${text}` } }, sessionId);

  if (text.includes("permission")) {
    const command = text.includes("inside") ? "ls -la" : "touch /tmp/bridge-test";
    const decision = /** @type {any} */ (
      await request("session/request_permission", {
        sessionId,
        toolCall: {
          toolCallId: "call-1",
          title: "Run a shell command",
          kind: "execute",
          status: "pending",
          rawInput: { command },
        },
        options: [
          { optionId: "allow-once", name: "Allow once", kind: "allow_once" },
          { optionId: "reject-once", name: "Reject", kind: "reject_once" },
        ],
      })
    );
    const allowed = decision?.outcome?.outcome === "selected" && decision.outcome.optionId === "allow-once";
    sessionUpdate(
      {
        sessionUpdate: "tool_call_update",
        toolCallId: "call-1",
        status: allowed ? "completed" : "failed",
        rawOutput: allowed ? "ran" : "denied",
      },
      sessionId,
    );
    sessionUpdate(
      { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `\npermission: ${allowed ? "allowed" : "denied"}` } },
      sessionId,
    );
  }

  if (text.includes("slow")) {
    await new Promise((resolve) => {
      session.resolvePrompt = resolve;
    });
    respond(message.id, { stopReason: session.cancelled ? "cancelled" : "end_turn" });
    return;
  }

  respond(message.id, {
    stopReason: "end_turn",
    usage: { inputTokens: 3, outputTokens: 4, totalTokens: 7 },
  });
}