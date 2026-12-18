// @ts-check
import assert from "node:assert/strict";
import { test } from "node:test";
import { createCredentialReader } from "../credentials.js";

/**
 * A fake of the parts of `ctx.integration` the reader uses.
 * @param {{ connections: Record<string, any[]>, active?: Record<string, any>, resolve: (c: any) => Promise<any> }} setup
 */
function fakeIntegration(setup) {
  let resolves = 0;
  const integration = {
    list: async () => ({
      data: Object.entries(setup.connections).map(([id, connections]) => ({ id, connections })),
    }),
    connection: {
      active: async (/** @type {string} */ id) => setup.active?.[id],
      resolve: async (/** @type {any} */ connection) => {
        resolves += 1;
        return setup.resolve(connection);
      },
    },
  };
  return { integration: /** @type {any} */ (integration), resolves: () => resolves };
}

const oauth = { id: "c1", type: "credential", method: "oauth", label: "work" };
const key = { id: "c2", type: "credential", method: "key", label: "default" };

test("reads resolved logins through the integration API, marking the active one", async () => {
  const { integration } = fakeIntegration({
    connections: { openai: [oauth], "opencode-go": [key], anthropic: [{ id: "e", type: "env" }] },
    active: { openai: oauth },
    resolve: async (c) =>
      c.id === "c1"
        ? { type: "oauth", access: "A", refresh: "R", expires: 5, metadata: { accountId: "acct" } }
        : { type: "key", key: "K" },
  });
  const rows = await createCredentialReader(integration).read();
  assert.deepEqual(rows, [
    {
      id: "c1",
      integration_id: "openai",
      label: "work",
      active: true,
      value: { accountId: "acct", type: "oauth", access: "A", refresh: "R", expires: 5, metadata: { accountId: "acct" } },
    },
    { id: "c2", integration_id: "opencode-go", label: "default", active: false, value: { type: "api", key: "K" } },
  ]);
});

test("a login OpenCode cannot resolve carries only its type and the reason, and is not retried for a minute", async () => {
  let now = 1000;
  const { integration, resolves } = fakeIntegration({
    connections: { openai: [oauth] },
    resolve: async () => {
      throw new Error("refresh_failed: invalid_grant");
    },
  });
  const reader = createCredentialReader(integration, { now: () => now });
  const [row] = await reader.read();
  assert.deepEqual(row?.value, { type: "oauth", resolve_error: "refresh_failed: invalid_grant" });
  await reader.read();
  assert.equal(resolves(), 1, "second read inside a minute reuses the failure");
  now += 61_000;
  await reader.read();
  assert.equal(resolves(), 2);
});

test("a failing list() falls back to each id's active login", async () => {
  const integration = /** @type {any} */ ({
    list: async () => {
      throw new Error("malformed login");
    },
    connection: {
      active: async (/** @type {string} */ id) => (id === "openai" ? oauth : undefined),
      resolve: async () => ({ type: "oauth", access: "A" }),
    },
  });
  const rows = await createCredentialReader(integration, { integrationIds: ["openai", "anthropic"] }).read();
  assert.equal(rows.length, 1);
  assert.equal(rows[0]?.integration_id, "openai");
  assert.equal(rows[0]?.active, true);
});
