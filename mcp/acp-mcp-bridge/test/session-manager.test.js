// @ts-check

import assert from "node:assert/strict";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { parseConfig } from "../src/config.js";
import { createLogger } from "../src/log.js";
import { SessionManager } from "../src/session-manager.js";

const here = path.dirname(fileURLToPath(import.meta.url));
const hangingAgent = path.join(here, "fixtures", "hanging-acp-agent.js");

/**
 * @param {string} target
 * @returns {SessionManager}
 */
function managerFor(target) {
  const config = parseConfig(["--target", target], {});
  return new SessionManager(config, createLogger("error"));
}

test("closeAll terminates a worker that is still starting", async () => {
  const manager = managerFor(`"${process.execPath}" "${hangingAgent}"`);
  const delegated = manager.delegate({ prompt: "hello" });
  void delegated.catch(() => {});
  const deadline = Date.now() + 5000;
  while (manager.startingChildren.size === 0 && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  const [child] = [...manager.startingChildren];
  assert.ok(child, "starting child is tracked before the handshake finishes");
  await manager.closeAll();
  await assert.rejects(delegated, (/** @type {any} */ error) => error?.code === "acp_start_failed" || error?.code === "shutting_down");
  assert.ok(child.exitCode !== null || child.signalCode !== null, "starting child was terminated");
  await assert.rejects(
    manager.delegate({ prompt: "again" }),
    (/** @type {any} */ error) => error?.code === "shutting_down",
  );
  await manager.closeAll();
});

test("delegate with an already-aborted signal spawns nothing", async () => {
  const manager = managerFor("unused acp");
  const controller = new AbortController();
  controller.abort();
  await assert.rejects(
    manager.delegate({ prompt: "hello", signal: controller.signal }),
    (/** @type {any} */ error) => error?.code === "cancelled",
  );
  assert.equal(manager.sessions.size, 0);
  assert.equal(manager.startingChildren.size, 0);
  await manager.closeAll();
});