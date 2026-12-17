/**
 * Allowance estimator checks, run against the built dist (`node scripts/test-allowance.mjs`
 * after `npm run build`): clean vs mixed intervals, reset epochs, plan-price conversion,
 * the weekly-only nominal anchor, and price-change detection.
 */
import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  buildAllowanceEstimate,
  poolOfModel,
} from "../dist/core/allowance.js";
import {
  appendAllowanceReadings,
  planPriceLookup as makePlanPriceLookup,
  readAllowanceReadings,
} from "../dist/core/allowance-history.js";
import { allowanceText } from "../dist/view/allowance.js";

const HOUR = 3_600_000;
const T0 = 1_700_000_000_000;
let passed = 0;
function check(name, fn) {
  fn();
  passed += 1;
  console.log(`ok - ${name}`);
}

function message(at, providerID, modelID, costUsd) {
  return { createdMs: at, providerID, modelID, costUsd, input: 1_000_000, output: 0, cacheRead: 0, cacheWrite: 0 };
}
function reading(at, providerId, window, percentRemaining, extra = {}) {
  return { t: at, providerId, family: "", window, percentRemaining, resetsAt: "R1", ...extra };
}
function planLookup(prices) {
  return (providerId, account) => prices[`${providerId}|${account ?? ""}`] ?? prices[providerId];
}

// Two models on one $20 OpenAI monthly pool: A burns 1%/interval at $2 API (0.1x),
// B burns 2%/interval at $2 API (0.2x), then an interval where both spend $1 (mixed).
{
  const readings = [];
  const messages = [];
  let percent = 100;
  for (let i = 0; i <= 10; i += 1) {
    readings.push(reading(T0 + i * HOUR, "openai", "month", percent));
    if (i < 5) messages.push(message(T0 + i * HOUR + 60_000, "openai", "model-a", 2));
    else if (i < 10) messages.push(message(T0 + i * HOUR + 60_000, "openai", "model-b", 2));
    percent -= i < 5 ? 1 : 2;
  }
  // One mixed interval at the end: both models $1 each, 1% burn, must not attribute.
  readings.push(reading(T0 + 11 * HOUR, "openai", "month", percent));
  messages.push(message(T0 + 10 * HOUR + 60_000, "openai", "model-a", 1));
  messages.push(message(T0 + 10 * HOUR + 120_000, "openai", "model-b", 1));
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["openai", messages]]),
    planPriceUsd: planLookup({ openai: 20 }),
    nowMs: T0 + 12 * HOUR,
  });
  check("clean intervals give dollar multipliers 0.1x and 0.2x", () => {
    assert.equal(report.pools.length, 1);
    const models = new Map(report.pools[0].models.map((row) => [row.modelID, row]));
    assert.ok(Math.abs((models.get("model-a")?.multiplier ?? -1) - 0.1) < 1e-9);
    assert.ok(Math.abs((models.get("model-b")?.multiplier ?? -1) - 0.2) < 1e-9);
    assert.equal(models.get("model-a")?.observations, 5);
    assert.equal(models.get("model-b")?.observations, 5);
  });
  check("cheaper model sorts first and baseline relativity holds", () => {
    assert.equal(report.pools[0].models[0]?.modelID, "model-a");
    const models = new Map(report.pools[0].models.map((row) => [row.modelID, row]));
    assert.ok(Math.abs((models.get("model-b")?.relativeMultiplier ?? -1) - 2) < 1e-9);
  });
  check("text report renders both models", () => {
    const text = allowanceText(report);
    assert.match(text, /model-a/);
    assert.match(text, /0\.100x/);
  });
}

// A reset epoch breaks pairing: the percent jump up must not become negative consumption.
{
  const readings = [
    reading(T0, "openai", "month", 50),
    reading(T0 + HOUR, "openai", "month", 49),
    reading(T0 + 2 * HOUR, "openai", "month", 100, { resetsAt: "R2" }),
    reading(T0 + 3 * HOUR, "openai", "month", 99, { resetsAt: "R2" }),
  ];
  const messages = [
    message(T0 + 60_000, "openai", "model-a", 2),
    message(T0 + 2 * HOUR + 60_000, "openai", "model-a", 2),
  ];
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["openai", messages]]),
    planPriceUsd: planLookup({ openai: 20 }),
    nowMs: T0 + 4 * HOUR,
  });
  check("reset epoch pairs only within itself (2 clean intervals)", () => {
    assert.equal(report.pools[0]?.cleanIntervals, 2);
    assert.equal(report.pools[0]?.models[0]?.observations, 2);
  });
}

// Without a plan price there is no dollar multiplier, but the percent rate and relativity remain.
{
  const readings = [reading(T0, "openai", "month", 100), reading(T0 + HOUR, "openai", "month", 99)];
  const messages = [message(T0 + 60_000, "openai", "model-a", 2)];
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["openai", messages]]),
    planPriceUsd: () => undefined,
    nowMs: T0 + 2 * HOUR,
  });
  check("no plan price: percent-per-dollar rate without a multiplier", () => {
    const row = report.pools[0]?.models[0];
    assert.equal(row?.multiplier, undefined);
    assert.ok(Math.abs((row?.anchorPercentPerApiUsd ?? -1) - 0.5) < 1e-9);
    assert.ok(Math.abs((row?.relativeMultiplier ?? -1) - 1) < 1e-9);
  });
}

// A weekly-only pool (Antigravity Gemini) anchors nominally: 100% of the week is worth
// 7/30.44 of the $20 plan, so a 4.348% weekly drop at $2 API is again 0.1x.
{
  const drop = (7 / 30.44) * 100 * 0.189; // ~4.348% of the weekly window for $0.20 at $2 API
  const readings = [
    reading(T0, "google-agy", "week", 100, { family: "gemini" }),
    reading(T0 + HOUR, "google-agy", "week", 100 - drop, { family: "gemini" }),
  ];
  const messages = [message(T0 + 60_000, "antigravity", "gemini-4-hydrogen", 2)];
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["google-agy/gemini", messages]]),
    planPriceUsd: planLookup({ "google-agy": 20 }),
    nowMs: T0 + 2 * HOUR,
  });
  check("weekly-only pool uses the nominal anchor and flags it estimated", () => {
    const pool = report.pools[0];
    assert.equal(pool?.anchorEstimated, true);
    assert.equal(pool?.anchorWindow, "week");
    assert.ok(Math.abs((pool?.models[0]?.multiplier ?? -1) - 0.1) < 0.01);
  });
  check("pool mapping sends antigravity gemini to the gemini family", () => {
    assert.deepEqual(poolOfModel("antigravity", "gemini-4-hydrogen"), {
      providerId: "google-agy",
      family: "gemini",
    });
    assert.deepEqual(poolOfModel("antigravity", "claude-sonnet-5-5"), {
      providerId: "google-agy",
      family: "claude_gpt",
    });
  });
}

// Six intervals at 0.1x, then three at 0.2x: the recent median doubles the prior one.
{
  const readings = [];
  const messages = [];
  let percent = 100;
  for (let i = 0; i <= 9; i += 1) {
    readings.push(reading(T0 + i * HOUR, "openai", "month", percent));
    if (i < 9) messages.push(message(T0 + i * HOUR + 60_000, "openai", "model-a", 2));
    percent -= i < 6 ? 1 : 2;
  }
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["openai", messages]]),
    planPriceUsd: planLookup({ openai: 20 }),
    nowMs: T0 + 10 * HOUR,
  });
  check("a doubled recent multiplier is flagged as a price increase", () => {
    const change = report.pools[0]?.models[0]?.change;
    assert.equal(change?.direction, "up");
    assert.ok(Math.abs((change?.from ?? -1) - 0.1) < 1e-9);
    assert.ok(Math.abs((change?.to ?? -1) - 0.2) < 1e-9);
  });
}

// History reading tolerates corrupt lines and drops expired readings.
{
  const dir = mkdtempSync(join(tmpdir(), "allowance-test-"));
  const file = join(dir, "history.jsonl");
  const good = reading(T0, "openai", "month", 90);
  const expired = reading(T0 - 90 * 24 * HOUR, "openai", "month", 80);
  writeFileSync(
    file,
    `${JSON.stringify(expired)}\nnot json\n${JSON.stringify(good)}\n`,
    "utf8",
  );
  const readings = await readAllowanceReadings(file, T0 + 2 * HOUR);
  check("history skips corrupt lines and expired readings", () => {
    assert.equal(readings.length, 1);
    assert.equal(readings[0]?.percentRemaining, 90);
  });
}

// Two $20 accounts each burning 1% over the same span cost $0.40 in total, not $0.80:
// at $2 of local API value the multiplier is 0.2x.
{
  const readings = [
    reading(T0, "openai", "month", 100, { account: "A-one" }),
    reading(T0 + HOUR, "openai", "month", 99, { account: "A-one" }),
    reading(T0, "openai", "month", 100, { account: "B-two" }),
    reading(T0 + HOUR, "openai", "month", 99, { account: "B-two" }),
  ];
  const messages = [message(T0 + 60_000, "openai", "model-a", 2)];
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["openai", messages]]),
    planPriceUsd: planLookup({ "openai|A-one": 20, "openai|B-two": 20 }),
    nowMs: T0 + 2 * HOUR,
  });
  check("two accounts over one span sum dollars without double-counting", () => {
    assert.ok(Math.abs((report.pools[0]?.models[0]?.multiplier ?? -1) - 0.2) < 1e-9);
  });
}

// Staggered accounts (change-only readings) merge into overlapping segments, each tallied once.
{
  const readings = [
    reading(T0, "openai", "month", 100, { account: "A-one" }),
    reading(T0 + 2 * HOUR, "openai", "month", 98, { account: "A-one" }),
    reading(T0 + HOUR, "openai", "month", 100, { account: "B-two" }),
    reading(T0 + 3 * HOUR, "openai", "month", 98, { account: "B-two" }),
  ];
  const messages = [0, 1, 2].map((i) =>
    message(T0 + i * HOUR + 30 * 60_000, "openai", "model-a", 1),
  );
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["openai", messages]]),
    planPriceUsd: planLookup({ "openai|A-one": 20, "openai|B-two": 20 }),
    nowMs: T0 + 4 * HOUR,
  });
  check("staggered account spans merge into three attributed segments", () => {
    assert.equal(report.pools[0]?.cleanIntervals, 3);
    assert.equal(report.pools[0]?.models[0]?.observations, 3);
  });
}

// Anthropic's weekly and weekly_fable rows share window "week" but are separate series.
{
  const readings = [
    reading(T0, "anthropic", "week", 100, { rowId: "anthropic.weekly" }),
    reading(T0 + HOUR, "anthropic", "week", 99, { rowId: "anthropic.weekly" }),
    reading(T0, "anthropic", "week", 100, { family: "weekly_fable", rowId: "anthropic.weekly_fable" }),
    reading(T0 + HOUR, "anthropic", "week", 90, { family: "weekly_fable", rowId: "anthropic.weekly_fable" }),
  ];
  const messages = [message(T0 + 60_000, "anthropic", "model-a", 2)];
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["anthropic", messages]]),
    planPriceUsd: planLookup({ anthropic: 20 }),
    nowMs: T0 + 2 * HOUR,
  });
  check("weekly and weekly_fable stay separate pools", () => {
    assert.deepEqual(
      report.pools.map((pool) => pool.key).sort(),
      ["anthropic", "anthropic/weekly_fable"],
    );
    assert.equal(report.pools.find((p) => p.key === "anthropic")?.models[0]?.observations, 1);
    assert.equal(
      report.pools.find((p) => p.key === "anthropic/weekly_fable")?.models.length,
      0,
    );
  });
}

// A priced model cannot claim an interval an unpriced model mostly filled with tokens.
{
  const readings = [reading(T0, "openai", "month", 100), reading(T0 + HOUR, "openai", "month", 99)];
  const messages = [
    { ...message(T0 + 60_000, "openai", "model-a", 10), input: 100_000 },
    { ...message(T0 + 120_000, "openai", "model-b", undefined), input: 1_000_000 },
  ];
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["openai", messages]]),
    planPriceUsd: planLookup({ openai: 20 }),
    nowMs: T0 + 2 * HOUR,
  });
  check("unpriced token majority blocks attribution", () => {
    assert.equal(report.pools[0]?.cleanIntervals, 0);
    assert.equal(report.pools[0]?.models.length, 0);
  });
}

// Month, week and five-hour windows over the same spans must agree on one multiplier.
{
  const readings = [
    reading(T0, "openai", "month", 100),
    reading(T0 + HOUR, "openai", "month", 99),
    reading(T0 + 2 * HOUR, "openai", "month", 98),
    reading(T0, "openai", "week", 100),
    reading(T0 + HOUR, "openai", "week", 96),
    reading(T0 + 2 * HOUR, "openai", "week", 92),
    reading(T0, "openai", "five_hour", 100),
    reading(T0 + HOUR, "openai", "five_hour", 60),
    reading(T0 + 2 * HOUR, "openai", "five_hour", 20),
  ];
  const messages = [0, 1].map((i) => message(T0 + i * HOUR + 60_000, "openai", "model-a", 2));
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["openai", messages]]),
    planPriceUsd: planLookup({ openai: 20 }),
    nowMs: T0 + 3 * HOUR,
  });
  check("all three windows calibrate to the same 0.1x", () => {
    assert.equal(report.pools[0]?.cleanIntervals, 6);
    assert.ok(Math.abs((report.pools[0]?.models[0]?.multiplier ?? -1) - 0.1) < 1e-9);
  });
}

// Burn with no matching local tokens lands in the unattributed residual, not on a model.
{
  const readings = [];
  const messages = [];
  let percent = 100;
  for (let i = 0; i <= 6; i += 1) {
    readings.push(reading(T0 + i * HOUR, "openai", "month", percent));
    if (i < 6) messages.push(message(T0 + i * HOUR + 60_000, "openai", "model-a", 2));
    percent -= i < 5 ? 1 : 2;
  }
  const report = buildAllowanceEstimate({
    readings,
    messagesByPool: new Map([["openai", messages]]),
    planPriceUsd: planLookup({ openai: 20 }),
    nowMs: T0 + 7 * HOUR,
  });
  check("unexplained burn shows up as unattributed share", () => {
    assert.ok(Math.abs((report.pools[0]?.unattributedShare ?? -1) - 1 / 7) < 1e-9);
  });
}

// The sampler stamps the provider's fetch time, and a restart does not re-append the file tail.
{
  const dir = mkdtempSync(join(tmpdir(), "allowance-test-"));
  const file = join(dir, "history.jsonl");
  const resetsAt = "2027-01-16T01:07:29.000Z";
  writeFileSync(
    file,
    `${JSON.stringify({ t: T0, providerId: "openai", account: "Plus", family: "", rowId: "openai.monthly", window: "month", percentRemaining: 90, resetsAt })}\n`,
    "utf8",
  );
  const snapshot = {
    version: 6,
    generatedAtMs: T0 + 10 * HOUR,
    resetNotices: [],
    serverId: "test",
    revision: 1,
    providers: [
      {
        providerId: "openai",
        label: "OpenAI",
        okAtMs: T0,
        refreshing: false,
        rows: [
          {
            id: "openai.monthly",
            providerId: "openai",
            account: "Plus",
            label: "Monthly",
            type: "quota",
            method: "remote_api",
            authority: "provider_reported",
            prominence: "primary",
            window: "month",
            percentRemaining: 90,
            resetsAt,
          },
        ],
      },
    ],
  };
  const appended = await appendAllowanceReadings(snapshot, file);
  check("restart seeding prevents re-appending the persisted percent", () => {
    assert.equal(appended, 0);
  });
  const moved = {
    ...snapshot,
    generatedAtMs: T0 + 11 * HOUR,
    providers: [
      { ...snapshot.providers[0], okAtMs: T0 + 5 * HOUR, rows: [{ ...snapshot.providers[0].rows[0], percentRemaining: 80 }] },
    ],
  };
  const appendedMoved = await appendAllowanceReadings(moved, file);
  const readings = await readAllowanceReadings(file, T0 + 12 * HOUR);
  check("readings carry the provider fetch time, not assembly time", () => {
    assert.equal(appendedMoved, 1);
    assert.equal(readings.at(-1)?.t, T0 + 5 * HOUR);
    assert.equal(readings.at(-1)?.percentRemaining, 80);
  });
  check("plan price lookup prefers accounts, then defaults, then the Plus guess", () => {
    const lookup = makePlanPriceLookup({
      defaults: { openai: 99 },
      accounts: { "openai|work": 42 },
    });
    assert.equal(lookup("openai", "work", ""), 42);
    assert.equal(lookup("openai", "other", ""), 99);
    assert.equal(makePlanPriceLookup({})("openai", "My Plus", ""), 20);
    assert.equal(makePlanPriceLookup({})("openai", "Free", ""), undefined);
  });
}

console.log(`\n${passed} allowance checks passed`);
