// @ts-check

/** An error with a stable code, reported in MCP tool results. */
export class BridgeError extends Error {
  /**
   * @param {string} message
   * @param {{ code?: string, cause?: unknown }} [options]
   */
  constructor(message, options = {}) {
    super(message, options.cause === undefined ? undefined : { cause: options.cause });
    this.name = "BridgeError";
    /** @type {string} */
    this.code = options.code ?? "bridge_error";
  }
}