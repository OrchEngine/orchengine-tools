// @ts-check

import assert from "node:assert/strict";
import { test } from "node:test";
import { decidePermission, selectOption } from "../src/permissions.js";

/** @typedef {import("@agentclientprotocol/sdk").RequestPermissionRequest} RequestPermissionRequest */

/**
 * @param {object} toolCall
 * @returns {RequestPermissionRequest}
 */
function request(toolCall) {
  return /** @type {RequestPermissionRequest} */ ({
    sessionId: "s1",
    toolCall: { toolCallId: "call-1", ...toolCall },
    options: [
      { optionId: "allow-once", name: "Allow once", kind: "allow_once" },
      { optionId: "reject-once", name: "Reject", kind: "reject_once" },
    ],
  });
}

const cwd = "/home/user/project";

test("read-only approves reads and rejects execution", () => {
  const allowed = decidePermission("read-only", request({ kind: "read" }), { cwd });
  assert.deepEqual(allowed.outcome, { outcome: "selected", optionId: "allow-once" });
  const denied = decidePermission("read-only", request({ kind: "execute" }), { cwd });
  assert.deepEqual(denied.outcome, { outcome: "selected", optionId: "reject-once" });
});

test("workspace rejects paths outside the workspace", () => {
  const outside = decidePermission("workspace", request({ kind: "edit", rawInput: { path: "/tmp/secret" } }), { cwd });
  assert.deepEqual(outside.outcome, { outcome: "selected", optionId: "reject-once" });
  const inside = decidePermission("workspace", request({ kind: "edit", rawInput: { path: `${cwd}/src/a.ts` } }), { cwd });
  assert.deepEqual(inside.outcome, { outcome: "selected", optionId: "allow-once" });
});

test("workspace rejects commands that reach outside the workspace", () => {
  const escaping = decidePermission("workspace", request({ kind: "execute", rawInput: { command: "touch /tmp/x" } }), { cwd });
  assert.deepEqual(escaping.outcome, { outcome: "selected", optionId: "reject-once" });
  const local = decidePermission("workspace", request({ kind: "execute", rawInput: { command: "ls -la src" } }), { cwd });
  assert.deepEqual(local.outcome, { outcome: "selected", optionId: "allow-once" });
});

test("workspace rejects relative path traversal", () => {
  for (const path of ["../../etc/passwd", "../secret.txt", "src/../../etc/passwd", ".."]) {
    const denied = decidePermission("workspace", request({ kind: "edit", rawInput: { path } }), { cwd });
    assert.deepEqual(denied.outcome, { outcome: "selected", optionId: "reject-once" }, path);
  }
  for (const path of ["src/a.ts", "./src/a.ts", "a.ts", "..foo/a.ts"]) {
    const allowed = decidePermission("workspace", request({ kind: "edit", rawInput: { path } }), { cwd });
    assert.deepEqual(allowed.outcome, { outcome: "selected", optionId: "allow-once" }, path);
  }
});

test("workspace rejects home-directory tokens in commands", () => {
  for (const command of ["cat ../../etc/passwd", "cat ../secret", "cat ~/secret.txt", "cat ~other/secret", "touch src/../../tmp/x"]) {
    const denied = decidePermission("workspace", request({ kind: "execute", rawInput: { command } }), { cwd });
    assert.deepEqual(denied.outcome, { outcome: "selected", optionId: "reject-once" }, command);
  }
  const allowed = decidePermission("workspace", request({ kind: "execute", rawInput: { command: "ls src/a.ts" } }), { cwd });
  assert.deepEqual(allowed.outcome, { outcome: "selected", optionId: "allow-once" });
});

test("auto approves everything", () => {
  const allowed = decidePermission("auto", request({ kind: "execute", rawInput: { command: "rm -rf /" } }), { cwd });
  assert.deepEqual(allowed.outcome, { outcome: "selected", optionId: "allow-once" });
});

test("selectOption falls back to cancelled when no matching option exists", () => {
  const response = selectOption(
    /** @type {RequestPermissionRequest} */ ({ sessionId: "s", toolCall: { toolCallId: "c" }, options: [] }),
    "allow",
  );
  assert.deepEqual(response.outcome, { outcome: "cancelled" });
});