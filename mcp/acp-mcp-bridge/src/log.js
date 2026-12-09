// @ts-check

const LEVELS = /** @type {const} */ ({ debug: 10, info: 20, warn: 30, error: 40 });

/** @typedef {keyof typeof LEVELS} LogLevel */

/**
 * Writes to stderr only: stdout is reserved for MCP JSON-RPC.
 * @param {LogLevel} [level]
 */
export function createLogger(level = "info") {
  const threshold = LEVELS[level] ?? LEVELS.info;
  /**
   * @param {LogLevel} kind
   * @param {string} message
   * @param {unknown} [detail]
   */
  const write = (kind, message, detail) => {
    if (LEVELS[kind] < threshold) return;
    let suffix = "";
    if (detail !== undefined) {
      if (detail instanceof Error) suffix = ` ${detail.stack ?? detail.message}`;
      else if (typeof detail === "string") suffix = ` ${detail}`;
      else {
        try {
          suffix = ` ${JSON.stringify(detail)}`;
        } catch {
          suffix = ` ${String(detail)}`;
        }
      }
    }
    process.stderr.write(`[acp-mcp-bridge ${new Date().toISOString()}] ${kind.toUpperCase()} ${message}${suffix}\n`);
  };
  return {
    /** @param {string} message @param {unknown} [detail] */
    debug: (message, detail) => write("debug", message, detail),
    /** @param {string} message @param {unknown} [detail] */
    info: (message, detail) => write("info", message, detail),
    /** @param {string} message @param {unknown} [detail] */
    warn: (message, detail) => write("warn", message, detail),
    /** @param {string} message @param {unknown} [detail] */
    error: (message, detail) => write("error", message, detail),
  };
}

/** @typedef {ReturnType<typeof createLogger>} Logger */