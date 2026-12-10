// @ts-check

import assert from "node:assert/strict";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { spawn } from "node:child_process";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { getDefaultEnvironment, StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, "..");
const bridgeBin = path.join(root, "bin", "acp-mcp-bridge.js");
const fakeAgent = path.join(here, "fixtures", "fake-acp-agent.js");

/**
 * @param {(client: Client) => Promise<void>} run
 * @param {{ env?: Record<string, string> }} [options]
 */
async function withBridge(run, options = {}) {
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [bridgeBin, "--target", `"${process.execPath}" "${fakeAgent}"`, "--timeout", "30"],
    env: { ...getDefaultEnvironment(), ...options.env },
    cwd: root,
    stderr: "pipe",
  });
  /** @type {import("node:stream").Readable | null} */ (transport.stderr)?.resume();
  const client = new Client({ name: "bridge-test", version: "0.0.0" });
  await client.connect(transport);
  try {
    await run(client);
  } finally {
    await client.close();
  }
}

/**
 * @param {Awaited<ReturnType<Client["callTool"]>>} result
 * @returns {any}
 */
function payload(result) {
  const content = /** @type {any} */ (result).content;
  assert.ok(Array.isArray(content) && content.length > 0, "tool result has content");
  const first = content[0];
  assert.equal(first.type, "text");
  return JSON.parse(first.text);
}

/**
 * @param {number} ms
 */
function delay(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

test("lists the four delegation tools", async () => {
  await withBridge(async (client) => {
    const { tools } = await client.listTools();
    assert.deepEqual(
      tools.map((tool) => tool.name).sort(),
      ["cancel_session", "continue_session", "delegate_task", "list_sessions"],
    );
  });
});

test("delegates a task and continues the same session", async () => {
  await withBridge(async (client) => {
    const first = payload(await client.callTool({ name: "delegate_task", arguments: { prompt: "hello" } }));
    assert.equal(first.agent, "Fake Agent");
    assert.equal(first.stopReason, "end_turn");
    assert.equal(first.text, "echo: hello");
    assert.equal(first.usage.totalTokens, 7);

    const second = payload(
      await client.callTool({ name: "continue_session", arguments: { session_id: first.session_id, prompt: "again" } }),
    );
    assert.equal(second.session_id, first.session_id);
    assert.equal(second.text, "echo: again");

    const sessions = payload(await client.callTool({ name: "list_sessions", arguments: {} }));
    const record = sessions.find((/** @type {any} */ item) => item.session_id === first.session_id);
    assert.equal(record.status, "idle");
    assert.equal(record.turns, 2);
  });
});

test("read-only mode denies a shell permission request", async () => {
  await withBridge(async (client) => {
    const result = payload(await client.callTool({ name: "delegate_task", arguments: { prompt: "permission check" } }));
    assert.match(result.text, /permission: denied/);
    assert.equal(result.toolCalls[0].status, "failed");
  });
});

test("workspace mode allows a command inside the workspace", async () => {
  await withBridge(async (client) => {
    const result = payload(
      await client.callTool({ name: "delegate_task", arguments: { prompt: "permission inside" } }),
    );
    assert.match(result.text, /permission: allowed/);
    assert.equal(result.toolCalls[0].status, "completed");
  }, { env: { ACP_BRIDGE_PERMISSION_MODE: "workspace" } });
});

test("refuses delegation past the depth limit", async () => {
  await withBridge(async (client) => {
    const result = await client.callTool({ name: "delegate_task", arguments: { prompt: "hello" } });
    assert.equal(result.isError, true);
    const error = payload(result);
    assert.equal(error.code, "max_depth");
  }, { env: { ACP_BRIDGE_DEPTH: "1" } });
});

test("times out a slow turn and cleans up", async () => {
  await withBridge(async (client) => {
    const result = await client.callTool({ name: "delegate_task", arguments: { prompt: "slow task", timeout_seconds: 1 } });
    assert.equal(result.isError, true);
    const error = payload(result);
    assert.equal(error.code, "timeout");
    const sessions = payload(await client.callTool({ name: "list_sessions", arguments: {} }));
    assert.equal(sessions[0].status, "failed");
  });
});

test("cancels a running turn", async () => {
  await withBridge(async (client) => {
    const delegated = client.callTool({ name: "delegate_task", arguments: { prompt: "slow task", timeout_seconds: 30 } });
    let sessionId = "";
    const deadline = Date.now() + 10_000;
    while (Date.now() < deadline && sessionId === "") {
      const sessions = payload(await client.callTool({ name: "list_sessions", arguments: {} }));
      const busy = sessions.find((/** @type {any} */ item) => item.status === "busy");
      if (busy) sessionId = busy.session_id;
      else await delay(100);
    }
    assert.notEqual(sessionId, "", "a busy session appears");
    const cancelled = payload(await client.callTool({ name: "cancel_session", arguments: { session_id: sessionId } }));
    assert.equal(cancelled.cancelled, true);
    const result = await delegated;
    assert.equal(result.isError, true);
    assert.equal(payload(result).code, "cancelled");
  });
});

test("host cancellation reaches the delegated turn", async () => {
  await withBridge(async (client) => {
    const controller = new AbortController();
    const delegated = client.callTool(
      { name: "delegate_task", arguments: { prompt: "slow task", timeout_seconds: 30 } },
      undefined,
      { signal: controller.signal },
    );
    void delegated.catch(() => {});
    let sessionId = "";
    const deadline = Date.now() + 10_000;
    while (Date.now() < deadline && sessionId === "") {
      const sessions = payload(await client.callTool({ name: "list_sessions", arguments: {} }));
      const busy = sessions.find((/** @type {any} */ item) => item.status === "busy");
      if (busy) sessionId = busy.session_id;
      else await delay(100);
    }
    assert.notEqual(sessionId, "", "a busy session appears");
    controller.abort();
    await assert.rejects(delegated);
    let status = "";
    const settleDeadline = Date.now() + 10_000;
    while (Date.now() < settleDeadline && status !== "cancelled") {
      const sessions = payload(await client.callTool({ name: "list_sessions", arguments: {} }));
      status = sessions.find((/** @type {any} */ item) => item.session_id === sessionId)?.status ?? "";
      if (status !== "cancelled") await delay(100);
    }
    assert.equal(status, "cancelled");
  });
});

test("rejects timeout_seconds beyond the Node timer ceiling", async () => {
  await withBridge(async (client) => {
    /** @type {any} */
    let outcome = null;
    let rejected = false;
    try {
      outcome = await client.callTool({ name: "delegate_task", arguments: { prompt: "hi", timeout_seconds: 2147484 } });
    } catch {
      rejected = true;
    }
    assert.ok(rejected || outcome?.isError === true, "oversized timeout is rejected instead of running");
  });
});

test("exits when stdin closes after a delegated session", async () => {
  const proc = spawn(
    process.execPath,
    [bridgeBin, "--target", `"${process.execPath}" "${fakeAgent}"`, "--timeout", "30"],
    { cwd: root, stdio: ["pipe", "pipe", "pipe"] },
  );
  proc.stderr?.resume();
  /** @type {any[]} */
  const received = [];
  let buffer = "";
  proc.stdout?.on("data", (chunk) => {
    buffer += String(chunk);
    let newline = buffer.indexOf("\n");
    while (newline !== -1) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      if (line.trim()) {
        try {
          received.push(JSON.parse(line));
        } catch {
          // Ignore non-JSON noise on stdout.
        }
      }
      newline = buffer.indexOf("\n");
    }
  });
  /**
   * @param {(message: any) => boolean} predicate
   * @param {number} [timeoutMs]
   */
  const waitFor = async (predicate, timeoutMs = 10000) => {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const found = received.find(predicate);
      if (found) return found;
      await delay(20);
    }
    throw new Error("timed out waiting for a bridge message");
  };
  /**
   * @param {unknown} message
   */
  const send = (message) => {
    proc.stdin?.write(`${JSON.stringify(message)}\n`);
  };
  try {
    send({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "stdin-test", version: "0" } },
    });
    await waitFor((message) => message.id === 1);
    send({ jsonrpc: "2.0", method: "notifications/initialized" });
    send({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "delegate_task", arguments: { prompt: "hello" } } });
    const call = await waitFor((message) => message.id === 2);
    assert.match(JSON.stringify(call), /echo: hello/);
    proc.stdin?.end();
    const outcome = await Promise.race([
      new Promise((resolve) => proc.once("exit", (code) => resolve(code))),
      delay(10000).then(() => "timeout"),
    ]);
    assert.equal(outcome, 0);
  } finally {
    if (proc.exitCode === null && proc.signalCode === null) proc.kill("SIGKILL");
  }
});
