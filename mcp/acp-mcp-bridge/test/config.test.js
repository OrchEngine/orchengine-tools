// @ts-check

import assert from "node:assert/strict";
import { test } from "node:test";
import { parseConfig, splitCommand } from "../src/config.js";

test("splitCommand keeps quoted arguments together", () => {
  assert.deepEqual(splitCommand("opencode acp"), ["opencode", "acp"]);
  assert.deepEqual(splitCommand(`"my agent" --flag 'x y'`), ["my agent", "--flag", "x y"]);
  assert.deepEqual(splitCommand(`agent ""`), ["agent", ""]);
  assert.throws(() => splitCommand(`agent "unterminated`), /Unterminated/);
});

test("parseConfig uses the preset target and defaults", () => {
  const config = parseConfig([], {}, { defaultTarget: "agy acp" });
  assert.equal(config.target, "agy acp");
  assert.equal(config.permissionMode, "read-only");
  assert.equal(config.maxDepth, 1);
  assert.equal(config.currentDepth, 0);
  assert.equal(config.timeoutSeconds, 300);
});

test("parseConfig reads flags and depth from the environment", () => {
  const config = parseConfig(
    ["--target", "opencode acp", "--permission-mode", "workspace", "--max-depth", "2", "--timeout=45"],
    { ACP_BRIDGE_DEPTH: "1" },
  );
  assert.equal(config.target, "opencode acp");
  assert.equal(config.permissionMode, "workspace");
  assert.equal(config.maxDepth, 2);
  assert.equal(config.currentDepth, 1);
  assert.equal(config.timeoutSeconds, 45);
});

test("parseConfig rejects bad input", () => {
  assert.throws(() => parseConfig([], {}), /No target command/);
  assert.throws(() => parseConfig(["--target", "x", "--permission-mode", "yolo"], {}), /Invalid permission mode/);
  assert.throws(() => parseConfig(["--target", "x", "--max-depth", "-1"], {}), /must be an integer/);
  assert.throws(() => parseConfig(["--target", "x", "--nope", "1"], {}), /Unknown|Unexpected|needs a value/);
});

test("parseConfig honors ACP_BRIDGE_TARGET when the preset is empty", () => {
  assert.equal(parseConfig([], { ACP_BRIDGE_TARGET: "opencode acp" }, { defaultTarget: "" }).target, "opencode acp");
  assert.equal(parseConfig([], { ACP_BRIDGE_TARGET: "opencode acp" }).target, "opencode acp");
  // A preset still wins over the environment, and the flag wins over both.
  assert.equal(parseConfig([], { ACP_BRIDGE_TARGET: "opencode acp" }, { defaultTarget: "agy acp" }).target, "agy acp");
  assert.equal(
    parseConfig(["--target", "other acp"], { ACP_BRIDGE_TARGET: "opencode acp" }, { defaultTarget: "agy acp" }).target,
    "other acp",
  );
  assert.throws(() => parseConfig([], { ACP_BRIDGE_TARGET: "" }, { defaultTarget: "" }), /No target command/);
});

test("parseConfig bounds the timeout to the Node timer ceiling", () => {
  assert.equal(parseConfig(["--target", "x", "--timeout", "2147483"], {}).timeoutSeconds, 2147483);
  assert.throws(() => parseConfig(["--target", "x", "--timeout", "2147484"], {}), /<= 2147483/);
  assert.throws(() => parseConfig(["--target", "x"], { ACP_BRIDGE_TIMEOUT_SECONDS: "9999999999" }), /<= 2147483/);
});

test("parseConfig honors help without a target", () => {
  const config = parseConfig(["--help"], {});
  assert.equal(config.help, true);
});