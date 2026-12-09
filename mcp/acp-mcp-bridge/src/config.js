// @ts-check

import { BridgeError } from "./errors.js";

export const PERMISSION_MODES = /** @type {const} */ (["read-only", "workspace", "auto"]);

/**
 * Largest whole-second timeout a Node timer can hold: timers are capped at
 * 2^31 - 1 milliseconds, and larger values overflow to ~1ms instead.
 */
export const MAX_TIMEOUT_SECONDS = 2147483;

/** @typedef {typeof PERMISSION_MODES[number]} PermissionMode */
/** @typedef {import("./log.js").LogLevel} LogLevel */

/**
 * @typedef {object} BridgeConfig
 * @property {string} target Command line of the ACP agent to drive.
 * @property {PermissionMode} permissionMode How ACP permission requests are answered.
 * @property {number} maxDepth Maximum delegation depth (0 disables delegation).
 * @property {number} currentDepth This bridge's depth, from ACP_BRIDGE_DEPTH.
 * @property {number} timeoutSeconds Default turn timeout.
 * @property {string} cwd Default working directory for delegated sessions.
 * @property {LogLevel} logLevel
 * @property {boolean} help
 * @property {boolean} version
 */

export const USAGE = `acp-mcp-bridge - expose an ACP agent as MCP delegation tools

Usage:
  acp-mcp-bridge [options]
  opencode-mcp [options]      (target defaults to "opencode acp")
  antigravity-mcp [options]   (target defaults to "agy acp")

Options:
  --target <command>          ACP agent command line, e.g. "opencode acp" or "agy acp"
  --permission-mode <mode>    read-only (default), workspace, or auto
  --max-depth <n>             Maximum delegation depth (default 1)
  --timeout <seconds>         Default turn timeout (default 300, max 2147483)
  --cwd <path>                Default working directory for sessions
  --log-level <level>         debug, info (default), warn, or error
  -h, --help                  Show this help
  -v, --version               Show the version

Environment:
  ACP_BRIDGE_TARGET, ACP_BRIDGE_PERMISSION_MODE, ACP_BRIDGE_MAX_DEPTH,
  ACP_BRIDGE_DEPTH, ACP_BRIDGE_TIMEOUT_SECONDS, ACP_BRIDGE_CWD,
  ACP_BRIDGE_LOG_LEVEL

The bridge speaks MCP over stdio (stdout) and logs to stderr.`;

const LOG_LEVELS = new Set(["debug", "info", "warn", "error"]);
const KNOWN_OPTIONS = new Set([
  "--target",
  "--permission-mode",
  "--max-depth",
  "--timeout",
  "--timeout-seconds",
  "--cwd",
  "--log-level",
]);

/**
 * @param {string[]} argv
 * @param {NodeJS.ProcessEnv} [env]
 * @param {{ defaultTarget?: string }} [preset]
 * @returns {BridgeConfig}
 */
export function parseConfig(argv, env = process.env, preset = {}) {
  /** @type {Map<string, string>} */
  const values = new Map();
  let help = false;
  let version = false;
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === "-h" || arg === "--help") {
      help = true;
      continue;
    }
    if (arg === "-v" || arg === "--version") {
      version = true;
      continue;
    }
    if (!arg.startsWith("--")) throw new BridgeError(`Unexpected argument: ${arg}`, { code: "usage" });
    const equals = arg.indexOf("=");
    const key = equals === -1 ? arg : arg.slice(0, equals);
    if (!KNOWN_OPTIONS.has(key)) throw new BridgeError(`Unknown option: ${key}`, { code: "usage" });
    if (equals !== -1) {
      values.set(key, arg.slice(equals + 1));
      continue;
    }
    const value = argv[index + 1];
    if (value === undefined || value.startsWith("--")) throw new BridgeError(`Option ${arg} needs a value`, { code: "usage" });
    values.set(key, value);
    index += 1;
  }

  const presetTarget = preset.defaultTarget?.trim() ? preset.defaultTarget : undefined;
  const target = values.get("--target") || presetTarget || env.ACP_BRIDGE_TARGET || "";
  const permissionRaw = values.get("--permission-mode") ?? env.ACP_BRIDGE_PERMISSION_MODE ?? "read-only";
  if (!PERMISSION_MODES.includes(/** @type {PermissionMode} */ (permissionRaw))) {
    throw new BridgeError(`Invalid permission mode "${permissionRaw}"; expected one of ${PERMISSION_MODES.join(", ")}`, { code: "usage" });
  }
  /** @type {PermissionMode} */
  const permissionMode = /** @type {PermissionMode} */ (permissionRaw);
  const maxDepth = parseInteger("--max-depth", values.get("--max-depth") ?? env.ACP_BRIDGE_MAX_DEPTH ?? "1", 0);
  const currentDepth = parseInteger("ACP_BRIDGE_DEPTH", env.ACP_BRIDGE_DEPTH ?? "0", 0);
  const timeoutSeconds = parseInteger(
    "--timeout",
    values.get("--timeout") ?? values.get("--timeout-seconds") ?? env.ACP_BRIDGE_TIMEOUT_SECONDS ?? "300",
    1,
    MAX_TIMEOUT_SECONDS,
  );
  const cwd = values.get("--cwd") ?? env.ACP_BRIDGE_CWD ?? process.cwd();
  const logLevelRaw = values.get("--log-level") ?? env.ACP_BRIDGE_LOG_LEVEL ?? "info";
  if (!LOG_LEVELS.has(logLevelRaw)) throw new BridgeError(`Invalid log level "${logLevelRaw}"`, { code: "usage" });

  if (!help && !version && target.trim().length === 0) {
    throw new BridgeError('No target command. Pass --target "opencode acp" (or use the opencode-mcp / antigravity-mcp preset).', { code: "usage" });
  }
  if (!help && !version && splitCommand(target).length === 0) {
    throw new BridgeError(`Target command "${target}" is empty`, { code: "usage" });
  }
  return {
    target,
    permissionMode,
    maxDepth,
    currentDepth,
    timeoutSeconds,
    cwd,
    logLevel: /** @type {LogLevel} */ (logLevelRaw),
    help,
    version,
  };
}

/**
 * @param {string} name
 * @param {string} raw
 * @param {number} minimum
 * @param {number} [maximum]
 * @returns {number}
 */
function parseInteger(name, raw, minimum, maximum) {
  const value = Number(raw);
  if (!Number.isInteger(value) || value < minimum) {
    throw new BridgeError(`${name} must be an integer >= ${minimum}, got "${raw}"`, { code: "usage" });
  }
  if (maximum !== undefined && value > maximum) {
    throw new BridgeError(`${name} must be an integer <= ${maximum}, got "${raw}"`, { code: "usage" });
  }
  return value;
}

/**
 * Splits a command line into argv, honoring single and double quotes.
 * @param {string} command
 * @returns {string[]}
 */
export function splitCommand(command) {
  /** @type {string[]} */
  const parts = [];
  let current = "";
  let quote = null;
  let started = false;
  for (let index = 0; index < command.length; index += 1) {
    const char = command[index];
    if (quote !== null) {
      if (char === quote) quote = null;
      else if (char === "\\" && quote === '"' && index + 1 < command.length) {
        current += command[index + 1];
        index += 1;
      } else current += char;
    } else if (char === "'" || char === '"') {
      quote = char;
      started = true;
    } else if (char === "\\" && index + 1 < command.length) {
      current += command[index + 1];
      started = true;
      index += 1;
    } else if (/\s/.test(char)) {
      if (started || current.length > 0) {
        parts.push(current);
        current = "";
        started = false;
      }
    } else {
      current += char;
      started = true;
    }
  }
  if (quote !== null) throw new BridgeError(`Unterminated ${quote} quote in target command`, { code: "usage" });
  if (started || current.length > 0) parts.push(current);
  return parts;
}