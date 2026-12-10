// Fixture harness: exercises the staged candidate's test seams in-process.
// Runs only inside the verifier's bwrap sandbox (no network, fake HOME/config,
// fake secret-tool/agy on PATH, fake fetch). Exits nonzero on any failure.
import { existsSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

await import("./fake-fetch.mjs");

const staged = process.env.QVF_STAGED;
const fixtureDir = process.env.FIXTURE_DATA_DIR; // .../fixture-src/data
const fixtureRoot = join(fixtureDir, "..");
const stateDir = process.env.FAKE_STATE_DIR;
const projectDir = join(fixtureRoot, "project");
const configDir = process.env.OPENCODE_CONFIG_DIR;

let failures = 0;
function check(name, cond, detail = "") {
  if (cond) {
    console.log(`HARNESS-OK ${name}`);
  } else {
    failures += 1;
    console.log(`HARNESS-FAIL ${name}${detail ? `: ${detail}` : ""}`);
  }
}
function resetState(...files) {
  for (const f of files) {
    try {
      rmSync(join(stateDir, f), { force: true });
    } catch {
      // best effort
    }
  }
}
function readState(name) {
  try {
    return readFileSync(join(stateDir, name), "utf8");
  } catch {
    return "";
  }
}
const dist = (p) => pathToFileURL(join(staged, "dist", p)).href;

// --- AGY CLI credential (lib/agy-cli-quota.js via fake secret-tool) ---
const agy = await import(dist("lib/agy-cli-quota.js"));
resetState("secret-tool-args.log", "secret-calls", "agy-args.log", "agy-http-calls", "fetch.log");
process.env.FAKE_SECRET_MODE = "valid";
const cred = await agy.readAgyCliCredential();
check("agy-credential-parsed", cred?.accessToken === "fixture-access-token-0001", JSON.stringify(cred));
check("agy-credential-email", cred?.email === "fixture@example.invalid", JSON.stringify(cred));
check("agy-credential-future-expiry", Number.isFinite(cred?.expiresAt) && cred.expiresAt > Date.now());
check("agy-has-auth", (await agy.hasAgyCliAuth()) === true);
const identity = await agy.getAgyCliIdentity();
check("agy-cli-identity-present", identity !== null && identity !== undefined);
check(
  "agy-secret-tool-args-exact",
  readState("secret-tool-args.log").split("\n").filter(Boolean).every((l) => l === "lookup service gemini username antigravity"),
  readState("secret-tool-args.log"),
);
process.env.FAKE_SECRET_MODE = "missing";
check("agy-credential-missing-is-null", (await agy.readAgyCliCredential()) === null);
check("agy-has-auth-false-when-missing", (await agy.hasAgyCliAuth()) === false);
process.env.FAKE_SECRET_MODE = "garbage";
check("agy-credential-garbage-is-null", (await agy.readAgyCliCredential()) === null);
process.env.FAKE_SECRET_MODE = "valid";

// --- AGY quota rows via fetchAgyCliAccount (fake fetch) ---
process.env.FAKE_AGY_HTTP_MODE = "ok";
resetState("agy-http-calls", "fetch.log");
const account = await agy.fetchAgyCliAccount(cred, (b) => b);
check("agy-account-login", account.login === "agy-cli", JSON.stringify(account).slice(0, 300));
check("agy-account-no-errors", account.errors.length === 0, JSON.stringify(account.errors));
check("agy-bucket-count", account.rows.length === 3, JSON.stringify(account.rows));
check(
  "agy-bucket-order-and-percent",
  JSON.stringify(account.rows.map((r) => r.percentRemaining)) === JSON.stringify([42, 87, 63]),
  JSON.stringify(account.rows.map((r) => [r.family, r.window, r.percentRemaining])),
);
check("agy-bucket-source-key", account.rows.every((r) => r.sourceKey === "agy-cli"));
check("agy-bucket-reset-preserved", account.rows.every((r) => typeof r.resetTimeIso === "string" && r.resetTimeIso.startsWith("2099-")));

// --- AGY expired token: refresh via fake `agy models`, then re-read secret ---
process.env.FAKE_SECRET_MODE = "expired-then-valid";
resetState("secret-calls", "agy-args.log", "agy-http-calls");
const expiredCred = await agy.readAgyCliCredential();
check("agy-expired-fixture-read", expiredCred?.accessToken === "fixture-access-token-expired", JSON.stringify(expiredCred));
const refreshedAccount = await agy.fetchAgyCliAccount(expiredCred, (b) => b);
check("agy-refresh-runs-agy-models", readState("agy-args.log").split("\n").includes("models"), readState("agy-args.log"));
check("agy-refresh-recovers-rows", refreshedAccount.rows.length === 3 && refreshedAccount.errors.length === 0, JSON.stringify(refreshedAccount).slice(0, 300));
process.env.FAKE_SECRET_MODE = "valid";

// --- AGY 401: refresh once and retry ---
process.env.FAKE_AGY_HTTP_MODE = "401-once";
resetState("agy-http-calls", "agy-args.log");
const retryAccount = await agy.fetchAgyCliAccount(cred, (b) => b);
check("agy-401-retries-after-refresh", retryAccount.rows.length === 3 && retryAccount.errors.length === 0, JSON.stringify(retryAccount).slice(0, 300));
check("agy-401-refresh-ran", readState("agy-args.log").split("\n").includes("models"), readState("agy-args.log"));

// --- AGY persistent 401: login_expired error, token never leaked ---
process.env.FAKE_AGY_HTTP_MODE = "401-always";
resetState("agy-http-calls");
const denied = await agy.fetchAgyCliAccount(cred, (b) => b);
check("agy-401-always-no-rows", denied.rows.length === 0 && denied.errors.length === 1, JSON.stringify(denied).slice(0, 300));
check("agy-401-always-login-expired", JSON.stringify(denied.errors).includes("login_expired"), JSON.stringify(denied.errors));
check("agy-token-not-leaked-in-errors", !JSON.stringify(denied.errors).includes("fixture-access-token-0001"));

// --- AGY empty summary: provider error, not a crash ---
process.env.FAKE_AGY_HTTP_MODE = "empty";
const emptyAccount = await agy.fetchAgyCliAccount(cred, (b) => b);
check("agy-empty-summary-errors", emptyAccount.rows.length === 0 && emptyAccount.errors.length === 1, JSON.stringify(emptyAccount).slice(0, 300));
check("agy-empty-summary-message", JSON.stringify(emptyAccount.errors).includes("Quota summary API unavailable"), JSON.stringify(emptyAccount.errors));
process.env.FAKE_AGY_HTTP_MODE = "ok";

// --- AGY bucket normalization (lib/google-agy.js) ---
const googleAgy = await import(dist("lib/google-agy.js"));
const dupBuckets = googleAgy.AGY_FLAVOR.toBuckets(
  {
    groups: [
      {
        displayName: "Gemini Models",
        buckets: [
          { window: "WEEKLY", remainingFraction: 0.42 },
          { window: "WEEKLY", remainingFraction: 0.3 },
          { window: "bogus", remainingFraction: 0.5 },
          { window: "WEEKLY", remainingFraction: "lots" },
          { window: "WEEKLY", remainingFraction: 1.4 },
        ],
      },
    ],
  },
  { sourceKey: "fixture" },
);
check("agy-buckets-dedup-most-constrained", dupBuckets.length === 1 && dupBuckets[0].percentRemaining === 30, JSON.stringify(dupBuckets));
let emptyThrows = false;
try {
  googleAgy.AGY_FLAVOR.toBuckets({}, { sourceKey: "fixture" });
} catch {
  emptyThrows = true;
}
check("agy-buckets-empty-throws", emptyThrows);

// --- google-agy provider: real agyRow through fetch() ---
const agyProvider = (await import(dist("providers/google-agy.js"))).googleAgyProvider;
check("agy-provider-id", agyProvider.id === "google-agy");
check("agy-provider-matches-antigravity-model", agyProvider.matchesCurrentModel("antigravity/some-model") === true);
check("agy-provider-matches-google-antigravity-model", agyProvider.matchesCurrentModel("google/antigravity-foo") === true);
check("agy-provider-rejects-other-model", agyProvider.matchesCurrentModel("openrouter/foo") === false);
check("agy-provider-available-with-cli-auth", (await agyProvider.isAvailable({ locationDirectory: projectDir })) === true);
const providerFetch = await agyProvider.fetch({ locationDirectory: projectDir, config: {} });
const cliAccount = providerFetch.accounts?.find((a) => a.login === "agy-cli");
check("agy-provider-fetch-cli-account", cliAccount !== undefined, JSON.stringify(providerFetch).slice(0, 400));
check(
  "agy-provider-fetch-debug-present",
  providerFetch.debug?.some((d) => d.key === "agy_cli_auth" && d.value === "present"),
  JSON.stringify(providerFetch.debug),
);
check(
  "agy-provider-row-keys",
  JSON.stringify(cliAccount?.rows?.map((r) => r.key)) === JSON.stringify(["gemini.weekly", "gemini.five_hour", "claude_gpt.weekly"]),
  JSON.stringify(cliAccount?.rows),
);
check(
  "agy-provider-row-labels-windows-percents",
  cliAccount?.rows?.[0]?.label === "Gemini Weekly" &&
    cliAccount?.rows?.[0]?.window === "week" &&
    cliAccount?.rows?.[0]?.percentRemaining === 42 &&
    cliAccount?.rows?.[1]?.label === "Gemini 5h" &&
    cliAccount?.rows?.[2]?.label === "Claude/GPT Weekly",
  JSON.stringify(cliAccount?.rows),
);

// --- Settings load + save roundtrip (settings/file.js, JSONC, patched imports) ---
const settingsFile = await import(dist("settings/file.js"));
const loaded = await settingsFile.loadSettings({ projectDir });
check("settings-file-exists", loaded.exists === true, loaded.path);
check("settings-file-no-issues", loaded.issues.length === 0, JSON.stringify(loaded.issues));
check("settings-version-6", loaded.settings.version === 6);
check("settings-sentinel-applied", loaded.settings.toast?.seconds === 7, JSON.stringify(loaded.settings.toast));
check("settings-default-filled", loaded.settings.sidebar?.show === true);
check(
  "settings-custom-providers-parsed",
  JSON.stringify(loaded.settings.providers?.custom?.map((c) => c.id)) === JSON.stringify(["fixture-local", "fixture-remote"]),
  JSON.stringify(loaded.settings.providers?.custom),
);
check("settings-pricing-bundled", loaded.settings.providers?.pricing?.source === "bundled");
const saved = await settingsFile.saveSettings({ toast: { seconds: 12 } });
check("settings-save-ok", saved.ok === true, JSON.stringify(saved.issues));
const savedText = readFileSync(join(configDir, "opencode-quota", "settings.jsonc"), "utf8");
check("settings-save-keeps-comment", savedText.includes("Fixture quota settings"), savedText.slice(0, 200));
check("settings-save-writes-value", /"seconds":\s*12/.test(savedText), savedText.slice(0, 300));
const reloaded = await settingsFile.loadSettings({ projectDir });
check("settings-reload-after-save", reloaded.settings.toast?.seconds === 12 && reloaded.issues.length === 0, JSON.stringify(reloaded.issues));

// --- Custom provider validation (lib/quota-providers.js) ---
const quotaProviders = await import(dist("lib/quota-providers.js"));
const validDefs = loaded.settings.providers.custom;
const validResult = quotaProviders.validateQuotaProviders(validDefs);
check("custom-definitions-valid", validResult.issues.length === 0 && validResult.value?.length === 2, JSON.stringify(validResult.issues));
const dupResult = quotaProviders.validateQuotaProviders([validDefs[0], validDefs[0]]);
check("custom-duplicate-id-rejected", dupResult.issues.length > 0);
const collision = quotaProviders.validateQuotaProviders([{ ...validDefs[0], id: "openrouter", providerId: "openrouter" }]);
check("custom-builtin-collision-rejected", collision.issues.length > 0, JSON.stringify(collision.issues));
const reserved = quotaProviders.validateQuotaProviders([{ ...validDefs[0], id: "quota-providers" }]);
check("custom-reserved-id-rejected", reserved.issues.length > 0, JSON.stringify(reserved.issues));

// --- Local-estimate custom provider, incl. the local "-calls" patch ---
const local = await import(dist("lib/quota-providers-local.js"));
const dayStart = Date.UTC(new Date().getUTCFullYear(), new Date().getUTCMonth(), new Date().getUTCDate());
const nowMs = dayStart + 3_600_000;
const msg = (id, atMs, providerID = "fixture-local") => ({
  id,
  role: "assistant",
  providerID,
  modelID: "fixture-model",
  time: { completed: atMs },
  tokens: { input: 10, output: 5, reasoning: 0, cache: { read: 0, write: 0 } },
});
const localDef = validDefs.find((d) => d.id === "fixture-local");
const withCalls = await local.collectLocalQuotaProviderEstimate(localDef, {
  nowMs,
  readMessages: async () => [
    msg("m1", dayStart + 60_000),
    msg("m2", dayStart + 120_000),
    msg("m3", dayStart + 180_000, "other-provider"),
    msg("m4", dayStart - 3_600_000),
  ],
});
const callsRow = withCalls.rows.find((r) => r.key === "daily-calls");
check("local-calls-row-present", callsRow !== undefined, JSON.stringify(withCalls.rows));
check("local-calls-row-text", callsRow?.text === "2 calls", JSON.stringify(callsRow));
check("local-calls-row-no-percent", callsRow?.percentRemaining === undefined, JSON.stringify(callsRow));
check("local-calls-row-type-usage", callsRow?.type === "usage", JSON.stringify(callsRow));
const dailyRow = withCalls.rows.find((r) => r.key === "daily");
check("local-daily-row-percent", dailyRow?.percentRemaining === 99.8, JSON.stringify(dailyRow));
const noCalls = await local.collectLocalQuotaProviderEstimate(localDef, {
  nowMs,
  readMessages: async () => [],
});
check("local-calls-row-absent-without-calls", noCalls.rows.every((r) => r.key !== "daily-calls"), JSON.stringify(noCalls.rows));
check(
  "local-daily-row-full-without-calls",
  noCalls.rows.find((r) => r.key === "daily")?.percentRemaining === 100,
  JSON.stringify(noCalls.rows),
);

// --- Real snapshot generated through the store (feeds `show --json` / Rune) ---
// The CLI's show --json reads this snapshot file; generating it through the
// candidate's own store check (fake fetch + fake secret-tool) exercises the
// full check -> persist -> export path with correct entry keys.
process.env.FAKE_SECRET_MODE = "valid";
process.env.FAKE_AGY_HTTP_MODE = "ok";
const cliShow = await import(dist("lib/cli-show.js"));
const storeModule = await import(dist("core/store.js"));
const providerSource = await import(dist("core/provider-source.js"));
const persist = await import(dist("core/persist.js"));
const quotaExport = await import(dist("lib/quota-export.js"));
const snapshotHost = {
  client: cliShow.createCliQuotaClient({
    directory: projectDir,
    anthropicBinaryPath: loaded.settings.providers.anthropic.binaryPath,
  }),
  workspaceRoot: projectDir,
  locationDirectory: projectDir,
  settings: () => loaded,
};
const snapshotPath = persist.snapshotFilePath();
const store = storeModule.createQuotaStore({
  source: () => providerSource.loadProviderSource(snapshotHost),
  file: snapshotPath,
});
let storeSnapshot;
try {
  storeSnapshot = await store.refresh({ reason: "manual" });
} finally {
  await store.dispose();
}
check("snapshot-file-written", existsSync(snapshotPath), snapshotPath);
const savedSnapshot = JSON.parse(readFileSync(snapshotPath, "utf8"));
check(
  "snapshot-entries-for-verified-providers",
  Object.keys(savedSnapshot.entries ?? {}).some((k) => k.startsWith("google-agy|")) &&
    Object.keys(savedSnapshot.entries ?? {}).some((k) => k.startsWith("quota-providers|")),
  Object.keys(savedSnapshot.entries ?? {}).join(","),
);
const exportData = quotaExport.buildQuotaExportFromSnapshot(storeSnapshot);
check("export-version-3", exportData.version === 3);
check("export-from-cache", exportData.fromCache === true);
check(
  "export-google-agy-ok-rows",
  exportData.providers["google-agy"]?.status === "ok" &&
    JSON.stringify(exportData.providers["google-agy"].entries.map((e) => e.percentRemaining)) ===
      JSON.stringify([42, 87, 63]),
  JSON.stringify(exportData.providers["google-agy"]),
);
check(
  "export-google-agy-rune-fields",
  exportData.providers["google-agy"].entries.every(
    (e) => typeof e.name === "string" && e.name.length > 0 && typeof e.percentRemaining === "number" && (e.resetAt === undefined || (typeof e.resetAt === "number" && e.resetAt > 0)),
  ),
  JSON.stringify(exportData.providers["google-agy"].entries),
);
check(
  "export-custom-providers-ok",
  exportData.providers["quota-providers"]?.status === "ok" &&
    exportData.providers["quota-providers"].entries.some((e) => e.percentRemaining === 55) &&
    exportData.providers["quota-providers"].entries.some((e) => e.percentRemaining === 100),
  JSON.stringify(exportData.providers["quota-providers"]),
);
check(
  "export-custom-sources-listed",
  ["fixture-local", "fixture-remote"].every((id) =>
    exportData.providers["quota-providers"].sources?.some((s) => s.id === id),
  ),
  JSON.stringify(exportData.providers["quota-providers"]?.sources),
);

// --- Server plugin + RPC declaration (dist/index.js, dist/rpc.js) ---
// The native Rune path calls the server plugin over RPC (snapshot/refresh,
// `changed` events) and only falls back to the CLI snapshot. Load the
// server export with a fake host ctx, capture the registered handlers, and
// invoke them under the fixture env; validate every handler output with
// the candidate's own Standard Schema output contract, which is what the
// OpenCode host enforces before a result reaches Rune.
const stdOk = (schema, value) => {
  const r = schema?.["~standard"]?.validate?.(value);
  return !!r && !r.issues;
};
const stdShape = (schema) =>
  schema?.["~standard"]?.version === 1 &&
  schema?.["~standard"]?.vendor === "opencode-quota" &&
  typeof schema?.["~standard"]?.validate === "function";
let rpcCleanup;
try {
  process.env.FAKE_SECRET_MODE = "valid";
  process.env.FAKE_AGY_HTTP_MODE = "ok";
  const rpcMod = await import(dist("rpc.js"));
  const { QuotaRpc, QUOTA_RPC_ID, isSettingsFilePath } = rpcMod;
  check("rpc-id-matches-rune", QUOTA_RPC_ID === "slkiser.opencode-quota" && QuotaRpc.id === QUOTA_RPC_ID, String(QUOTA_RPC_ID));
  const methodNames = Object.keys(QuotaRpc.methods ?? {});
  check(
    "rpc-declares-rune-methods",
    ["snapshot", "refresh", "notices", "noticeList", "status", "usage", "downloadPrices", "settings", "saveSettings", "settingsSchema"].every((m) => methodNames.includes(m)),
    methodNames.join(","),
  );
  check(
    "rpc-every-schema-is-standard",
    methodNames.every((m) => stdShape(QuotaRpc.methods[m].input) && stdShape(QuotaRpc.methods[m].output)) && stdShape(QuotaRpc.events?.changed?.schema),
  );
  check("rpc-changed-event-declared", !!QuotaRpc.events?.changed?.schema);
  check("rpc-snapshot-input-undefined-is-empty-object", stdOk(QuotaRpc.methods.snapshot.input, undefined) && QuotaRpc.methods.snapshot.input["~standard"].validate(undefined)?.value?.sessionID === undefined);
  check("rpc-snapshot-input-rejects-null", !stdOk(QuotaRpc.methods.snapshot.input, null));
  check("rpc-snapshot-input-rejects-nonstring-session", !stdOk(QuotaRpc.methods.snapshot.input, { sessionID: 7 }));
  check("rpc-refresh-input-manual-ok", stdOk(QuotaRpc.methods.refresh.input, { reason: "manual" }));
  check("rpc-refresh-input-poll-with-providers-ok", stdOk(QuotaRpc.methods.refresh.input, { reason: "poll", providerIds: ["google-agy"] }));
  check("rpc-refresh-input-rejects-bogus-reason", !stdOk(QuotaRpc.methods.refresh.input, { reason: "bogus" }));
  check("rpc-refresh-input-rejects-missing-reason", !stdOk(QuotaRpc.methods.refresh.input, undefined));
  check("rpc-usage-input-today-ok", stdOk(QuotaRpc.methods.usage.input, { range: "today" }));
  check("rpc-usage-input-between-ok", stdOk(QuotaRpc.methods.usage.input, { range: "between", from: "2026-01-01", to: "2026-01-31" }));
  check("rpc-usage-input-between-inverted-rejected", !stdOk(QuotaRpc.methods.usage.input, { range: "between", from: "2026-02-01", to: "2026-01-01" }));
  check("rpc-usage-input-session-needs-id", !stdOk(QuotaRpc.methods.usage.input, { range: "session" }));
  check("rpc-save-settings-input-ok", stdOk(QuotaRpc.methods.saveSettings.input, { patch: { toast: { seconds: 15 } } }));
  check("rpc-save-settings-input-rejects-null-patch", !stdOk(QuotaRpc.methods.saveSettings.input, { patch: null }));
  check(
    "rpc-save-settings-input-custom-enabled-shape",
    stdOk(QuotaRpc.methods.saveSettings.input, { patch: {}, customEnabled: { "fixture-local": { enabled: true, fingerprint: "abc" } } }) &&
      !stdOk(QuotaRpc.methods.saveSettings.input, { patch: {}, customEnabled: { x: { enabled: "yes" } } }),
  );
  check("rpc-snapshot-output-contract", stdOk(QuotaRpc.methods.snapshot.output, { snapshot: { providers: [] } }) && !stdOk(QuotaRpc.methods.snapshot.output, {}));
  check("rpc-status-output-contract", stdOk(QuotaRpc.methods.status.output, { text: "x" }) && !stdOk(QuotaRpc.methods.status.output, {}));
  check("rpc-settings-output-contract", stdOk(QuotaRpc.methods.settings.output, { values: {}, fromFile: [], providers: [], custom: [] }));
  check(
    "rpc-settings-schema-output-contract",
    stdOk(QuotaRpc.methods.settingsSchema.output, { rules: { "toast.seconds": { kind: "number" } }, path: "/fixture/opencode-quota/settings.jsonc" }) &&
      !stdOk(QuotaRpc.methods.settingsSchema.output, { rules: {}, path: "/fixture/other.json" }),
  );
  check("rpc-notices-output-contract", stdOk(QuotaRpc.methods.notices.output, { homeLine: "" }) && !stdOk(QuotaRpc.methods.notices.output, { homeLine: 1 }));
  check("rpc-changed-event-schema", stdOk(QuotaRpc.events.changed.schema, { snapshot: { providers: [] } }) && !stdOk(QuotaRpc.events.changed.schema, {}));
  check("rpc-settings-file-path-helper", isSettingsFilePath("/x/opencode-quota/settings.jsonc") === true && isSettingsFilePath("/x/settings.jsonc") === false);

  // Server export loads (runtime peers must be installed in the staging dir).
  const indexMod = await import(dist("index.js"));
  check("index-default-plugin-id", indexMod.default?.id === "@slkiser/opencode-quota.server", String(indexMod.default?.id));
  check("index-default-setup-function", typeof indexMod.default?.setup === "function");
  check(
    "index-named-exports",
    Array.isArray(indexMod.QUOTA_PROVIDER_MODES) &&
      indexMod.QUOTA_PROVIDER_MODES.includes("remote-api") &&
      indexMod.QUOTA_PROVIDER_MODES.includes("local-estimate") &&
      Array.isArray(indexMod.QUOTA_PROVIDER_REMOTE_FORMATS) &&
      indexMod.QUOTA_PROVIDER_REMOTE_FORMATS.includes("json-v1") &&
      typeof indexMod.validateQuotaProviders === "function",
  );

  // Fake host ctx: enough of the OpenCode plugin API for setup() to run.
  const captured = { declaration: null, handlers: null, events: [], tools: [], commands: [], hooks: [] };
  const fakeCtx = {
    app: { version: "fixture-host", channel: "fixture" },
    location: { directory: projectDir },
    options: {},
    provider: { list: async () => ({ data: ["google-agy", "openrouter", "fixture-local", "fixture-remote"].map((id) => ({ id, name: id })) }) },
    rpc: {
      register: async (decl, handlers) => {
        captured.declaration = decl;
        captured.handlers = handlers;
        return { events: { emit: async (name, payload) => { captured.events.push({ name, payload }); } } };
      },
    },
    tool: { transform: async (fn) => { await fn({ add: (t) => captured.tools.push(t.name) }); } },
    command: {
      transform: async (fn) => { await fn({ add: (c) => captured.commands.push(c.name) }); },
      reload: async () => {},
    },
    session: {
      hook: async (name) => { captured.hooks.push(name); },
      wait: async () => {},
      prompt: async () => {},
      get: async () => { throw new Error("fixture: no such session"); },
    },
    event: {
      subscribe: async function* ({ signal }) {
        await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }));
      },
    },
    integration: {
      list: async () => ({ data: [] }),
      connection: { active: async () => undefined },
    },
  };
  rpcCleanup = await indexMod.default.setup(fakeCtx);
  check("rpc-setup-registers-candidate-declaration", captured.declaration === QuotaRpc && captured.declaration?.id === QUOTA_RPC_ID);
  check(
    "rpc-setup-handlers-cover-all-methods",
    !!captured.handlers && methodNames.every((m) => typeof captured.handlers[m] === "function"),
    Object.keys(captured.handlers ?? {}).join(","),
  );
  check("rpc-setup-tools-and-commands", captured.tools.includes("quota_status") && captured.commands.includes("quota") && captured.commands.includes("quota_status") && captured.commands.includes("quota_usage"), `${captured.tools}|${captured.commands}`);

  const RUNE_WINDOWS = new Set(["rpm", "hour", "five_hour", "session", "day", "week", "month", "year", "mcp", "code_review"]);
  const assertRpcSnapshot = (label, result) => {
    check(`rpc-${label}-output-schema-valid`, stdOk(QuotaRpc.methods.snapshot.output, result), JSON.stringify(result).slice(0, 200));
    const snap = result?.snapshot;
    const providers = Array.isArray(snap?.providers) ? snap.providers : [];
    const agyP = providers.find((p) => p.providerId === "google-agy");
    check(`rpc-${label}-snapshot-providers-array`, Array.isArray(snap?.providers));
    check(
      `rpc-${label}-google-agy-rows-rune-shape`,
      !!agyP &&
        JSON.stringify((agyP.rows ?? []).map((r) => r.percentRemaining).sort((a, b) => a - b)) === JSON.stringify([42, 63, 87]) &&
        (agyP.rows ?? []).every((r) => RUNE_WINDOWS.has(r.window) && Number.isFinite(Date.parse(r.resetsAt ?? "")) && typeof r.label === "string"),
      JSON.stringify(agyP).slice(0, 300),
    );
    check(`rpc-${label}-google-agy-ok-at-ms`, Number.isFinite(agyP?.okAtMs) && agyP.okAtMs > 0, String(agyP?.okAtMs));
    const qpP = providers.find((p) => p.providerId === "quota-providers");
    check(
      `rpc-${label}-custom-provider-rows`,
      !!qpP && (qpP.rows ?? []).some((r) => r.percentRemaining === 55) && (qpP.rows ?? []).some((r) => r.percentRemaining === 100),
      JSON.stringify(qpP).slice(0, 300),
    );
    check(
      `rpc-${label}-snapshot-settings-for-clients`,
      !!snap?.settings &&
        typeof snap.settings.values === "object" &&
        Array.isArray(snap.settings.providers) &&
        snap.settings.providers.some((p) => p.id === "google-agy") &&
        JSON.stringify((snap.settings.custom ?? []).map((c) => c.id).sort()) === JSON.stringify(["fixture-local", "fixture-remote"]) &&
        (snap.settings.custom ?? []).every((c) => /^[0-9a-f]{64}$/.test(c.fingerprint ?? "")),
      JSON.stringify(snap?.settings).slice(0, 300),
    );
    check(`rpc-${label}-snapshot-words`, !!snap?.words && typeof snap.words === "object");
  };

  if (captured.handlers) {
    assertRpcSnapshot("snapshot", await captured.handlers.snapshot({}));
    assertRpcSnapshot("refresh", await captured.handlers.refresh({ reason: "manual" }));

    const stagedVersion = JSON.parse(readFileSync(join(staged, "package.json"), "utf8")).version;
    const statusOut = await captured.handlers.status({});
    check("rpc-status-output-schema-valid", stdOk(QuotaRpc.methods.status.output, statusOut));
    check(
      "rpc-status-text-version-and-agy",
      typeof statusOut?.text === "string" &&
        statusOut.text.includes(`v${stagedVersion}`) &&
        statusOut.text.includes("google-agy") &&
        statusOut.text.includes("42% left"),
      String(statusOut?.text).slice(0, 300),
    );

    const settingsOut = await captured.handlers.settings({});
    check("rpc-settings-output-schema-valid", stdOk(QuotaRpc.methods.settings.output, settingsOut));
    check("rpc-settings-values-from-fixture-file", settingsOut?.values?.["toast.seconds"] === 12, JSON.stringify(settingsOut?.values?.["toast.seconds"]));

    const saveOut = await captured.handlers.saveSettings({ patch: { toast: { seconds: 15 } } });
    check("rpc-save-settings-output-schema-valid", stdOk(QuotaRpc.methods.saveSettings.output, saveOut));
    check("rpc-save-settings-applied", saveOut?.ok === true && Array.isArray(saveOut.issues) && saveOut.issues.length === 0, JSON.stringify(saveOut));
    const settingsAfter = await captured.handlers.settings({});
    check("rpc-save-settings-visible-on-reread", settingsAfter?.values?.["toast.seconds"] === 15, JSON.stringify(settingsAfter?.values?.["toast.seconds"]));

    const schemaOut = await captured.handlers.settingsSchema({});
    check("rpc-settings-schema-handler-output-valid", stdOk(QuotaRpc.methods.settingsSchema.output, schemaOut), JSON.stringify(schemaOut).slice(0, 200));
    check(
      "rpc-settings-schema-rules-and-path",
      schemaOut?.rules?.["providers.custom"]?.kind === "customProviders" && String(schemaOut?.path).endsWith("/opencode-quota/settings.jsonc"),
      String(schemaOut?.path),
    );
    let rulesRoundtrip = false;
    try {
      JSON.parse(JSON.stringify(schemaOut.rules));
      rulesRoundtrip = true;
    } catch {
      rulesRoundtrip = false;
    }
    check("rpc-settings-schema-rules-json-roundtrip", rulesRoundtrip);

    const noticesOut = await captured.handlers.notices({});
    check("rpc-notices-output", stdOk(QuotaRpc.methods.notices.output, noticesOut) && typeof noticesOut?.homeLine === "string");
    const noticeListOut = await captured.handlers.noticeList({});
    check("rpc-notice-list-output", stdOk(QuotaRpc.methods.noticeList.output, noticeListOut) && Array.isArray(noticeListOut?.notices));

    let usageOut;
    let usageErr = "";
    try {
      usageOut = await captured.handlers.usage({ range: "today" });
    } catch (err) {
      usageErr = err instanceof Error ? `${err.message} :: ${(err.stack ?? "").split("\n").slice(1, 6).join(" <- ")}` : String(err);
    }
    check("rpc-usage-output", !!usageOut && stdOk(QuotaRpc.methods.usage.output, usageOut), usageErr || JSON.stringify(usageOut).slice(0, 200));  }

  // The `changed` event (what Rune listens to for pushed snapshots).
  let changedPayload;
  for (let i = 0; i < 50 && !changedPayload; i += 1) {
    changedPayload = captured.events.find(
      (e) => e.name === "changed" && e.payload?.snapshot?.providers?.some((p) => p.providerId === "google-agy" && (p.rows ?? []).length > 0),
    )?.payload;
    if (!changedPayload) await new Promise((r) => setTimeout(r, 100));
  }
  check("rpc-changed-event-emitted-with-snapshot", !!changedPayload && stdOk(QuotaRpc.events.changed.schema, changedPayload), `events=${captured.events.length}`);
} catch (err) {
  check("rpc-server-export-and-handlers-run", false, err instanceof Error ? `${err.message}\n${err.stack}`.slice(0, 600) : String(err));
} finally {
  try {
    await rpcCleanup?.();
  } catch {
    // Cleanup is best-effort in the harness; process exit follows.
  }
}

// --- Settings schema provider ids ---
const schema = await import(dist("settings/schema.js"));
check("schema-provider-ids-include-custom", schema.PROVIDER_IDS.includes("custom"), schema.PROVIDER_IDS.join(","));
check("schema-provider-ids-include-google-agy", schema.PROVIDER_IDS.includes("google-agy"), schema.PROVIDER_IDS.join(","));
const offCheck = schema.checkSetting("providers.off", ["google-agy", "custom"]);
check("schema-providers-off-accepts-verified-ids", offCheck.issues.length === 0, JSON.stringify(offCheck.issues));

console.log(failures === 0 ? "HARNESS-RESULT pass" : `HARNESS-RESULT fail (${failures})`);
process.exit(failures === 0 ? 0 : 1);
