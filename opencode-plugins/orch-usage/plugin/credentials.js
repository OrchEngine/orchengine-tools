// @ts-check
/**
 * Gathers OpenCode's logins for the binary. Logins are read through OpenCode's integration API
 * (`ctx.integration`), never from its database, so OpenCode refreshes an expiring OAuth token
 * itself: refresh tokens rotate, and a refresh made outside OpenCode could log the user out.
 * The binary only ever receives what `resolve()` returned.
 */

/**
 * The OpenCode integration ids the quota providers sign in with (the binary picks what it
 * needs): ChatGPT/Codex, Claude, Antigravity (and its older ids), and OpenCode Go with its
 * legacy `opencode` alias.
 */
export const INTEGRATION_IDS = [
  "openai",
  "codex",
  "chatgpt",
  "anthropic",
  "google",
  "google-agy",
  "opencode-agy-auth",
  "opencode-go",
  "opencode",
];

/** @typedef {import("@opencode/plugin").Plugin.Context["integration"]} Integration */
/** @typedef {Pick<Integration, "list" | "connection">} CredentialIntegration */
/** @typedef {import("./types.js").Credential} Credential */

/** A login that failed to resolve is not tried again for this long. */
const FAILED_RETRY_MS = 60_000;

/** @param {unknown} error */
function errorText(error) {
  return error instanceof Error ? error.message : String(error);
}

/**
 * Builds the reader. `read()` answers every credential connection of `integrationIds`, resolved
 * (and refreshed) by OpenCode, in the shape of `Credential` in types.zig.
 * @param {CredentialIntegration} integration
 * @param {{ integrationIds?: readonly string[], now?: () => number }} [options]
 */
export function createCredentialReader(integration, options = {}) {
  const integrationIds = options.integrationIds ?? INTEGRATION_IDS;
  const now = options.now ?? Date.now;
  /** @type {Map<string, { at: number, error: string }>} */
  const failures = new Map();

  /**
   * The connections of each wanted id: all of them for ids `list()` shows, the active one for
   * any other id. `active` is the connection `active()` reports for the id.
   */
  async function connections() {
    /** @type {Map<string, readonly any[]> | undefined} */
    let listed;
    try {
      const { data } = await integration.list();
      listed = new Map(data.map((info) => [info.id, info.connections]));
    } catch {
      // One malformed login anywhere makes list() fail; each id's active login still reads.
    }
    /** @type {Array<{ integrationId: string, connection: any, active: boolean }>} */
    const slots = [];
    for (const integrationId of integrationIds) {
      /** @type {any} */
      let active;
      try {
        active = await integration.connection.active(integrationId);
      } catch {
        active = undefined;
      }
      const known = listed?.get(integrationId);
      const all = known ?? (active ? [active] : []);
      for (const connection of all) {
        if (connection.type !== "credential") continue;
        slots.push({
          integrationId,
          connection,
          active: active?.type === "credential" && active.id === connection.id,
        });
      }
    }
    return slots;
  }

  /** @returns {Promise<Credential[]>} */
  async function read() {
    const slots = await connections();
    return Promise.all(
      slots.map(async ({ integrationId, connection, active }) => {
        const base = {
          id: String(connection.id),
          integration_id: integrationId,
          label: String(connection.label ?? ""),
          active,
        };
        const failure = failures.get(connection.id);
        if (failure && now() - failure.at < FAILED_RETRY_MS) {
          return { ...base, value: failedValue(connection, failure.error) };
        }
        try {
          const resolved = await integration.connection.resolve(connection);
          if (resolved === undefined) throw new Error("resolve_empty: OpenCode returned no login");
          failures.delete(connection.id);
          return { ...base, value: flatten(resolved) };
        } catch (error) {
          const text = errorText(error);
          failures.set(connection.id, { at: now(), error: text });
          return { ...base, value: failedValue(connection, text) };
        }
      }),
    );
  }

  return { read };
}

/**
 * The value the providers read: metadata fields on top (kept under `metadata` too), a `key`
 * login's type spelled `api`.
 * @param {any} resolved
 * @returns {Record<string, unknown>}
 */
function flatten(resolved) {
  /** @type {Record<string, unknown>} */
  const flat = { ...resolved.metadata, ...resolved };
  if (flat.type === "key") flat.type = "api";
  return flat;
}

/**
 * A login OpenCode could not return: its type and why, no secrets.
 * @param {any} connection
 * @param {string} error
 * @returns {Record<string, unknown>}
 */
function failedValue(connection, error) {
  return {
    type: connection.method === "key" ? "api" : String(connection.method),
    resolve_error: error,
  };
}
