// @ts-check
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { meter, modelOptions, poolOptions, quotaOptions } from "../tui-view.js";

const fixture = (/** @type {string} */ name) =>
  JSON.parse(readFileSync(fileURLToPath(new URL(`./fixtures/${name}`, import.meta.url)), "utf8"));

test("quota options draw label, value_text, detail_text and a meter per row, grouped by provider", () => {
  const options = quotaOptions({ snapshot: fixture("snapshot.json"), error: null, refreshing: false });
  const five = options.find((option) => option.value === "openai.five_hour");
  assert.equal(five?.title, "Plus 5h");
  assert.equal(five?.footer, "42% left");
  assert.equal(five?.description, "▰▰▰▰▱▱▱▱▱▱  resets in 3h 0m");
  assert.equal(five?.category, "OpenAI");
  const failed = options.find((option) => option.value === "anthropic:error");
  assert.equal(failed?.description, "login expired, sign in again in OpenCode");
  assert.equal(options.at(-1)?.value, "orch-usage:refresh");
});

test("a failed refresh is shown first, even with no snapshot", () => {
  const options = quotaOptions({ snapshot: null, error: "timed out", refreshing: false });
  assert.equal(options[0]?.description, "timed out");
});

test("meter clamps and ignores a missing percent", () => {
  assert.equal(meter(null), "");
  assert.equal(meter(-5), "▱▱▱▱▱▱▱▱▱▱");
  assert.equal(meter(250), "▰▰▰▰▰▰▰▰▰▰");
});

test("allowance pools and models are drawn from the report", () => {
  const { pools } = fixture("allowance.json");
  const [pool] = poolOptions(pools);
  assert.deepEqual(pool, {
    title: "OpenAI Plus",
    value: "openai:cred_1",
    description: "Plus · $20/mo · baseline gpt-5 · 10% of burn unattributed · 10% of burn could not be attributed",
    footer: "2 models",
  });
  const models = modelOptions(pools[0]);
  assert.equal(models[0]?.footer, "0.12x");
  assert.equal(models[1]?.description, "low confidence, 1 samples");
});
