// @ts-check

import assert from "node:assert/strict";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { AcpAgentSession } from "../src/acp-client.js";

const here = path.dirname(fileURLToPath(import.meta.url));
const hangingAgent = path.join(here, "fixtures", "hanging-acp-agent.js");
const fakeAgent = path.join(here, "fixtures", "fake-acp-agent.js");

test("startup times out when the agent never answers initialize", async () => {
  await assert.rejects(
    AcpAgentSession.start({
      command: [process.execPath, hangingAgent],
      cwd: here,
      permissionMode: "read-only",
      timeoutMs: 300,
    }),
    (/** @type {any} */ error) => error?.code === "acp_start_failed",
  );
});

test("prompt rejects a timeout beyond the Node timer ceiling", async () => {
  const session = await AcpAgentSession.start({
    command: [process.execPath, fakeAgent],
    cwd: here,
    permissionMode: "read-only",
  });
  try {
    await assert.rejects(
      session.prompt("hello", { timeoutSeconds: 2147484 }),
      (/** @type {any} */ error) => error?.code === "usage",
    );
  } finally {
    await session.close();
  }
});