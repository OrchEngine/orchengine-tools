// @ts-check

import os from "node:os";
import path from "node:path";

/** @typedef {import("@agentclientprotocol/sdk").RequestPermissionRequest} RequestPermissionRequest */
/** @typedef {import("@agentclientprotocol/sdk").RequestPermissionResponse} RequestPermissionResponse */
/** @typedef {import("@agentclientprotocol/sdk").PermissionOption} PermissionOption */
/** @typedef {import("./config.js").PermissionMode} PermissionMode */
/** @typedef {import("./log.js").Logger} Logger */

const READ_KINDS = new Set(["read", "search", "think"]);
const PATH_KEYS = new Set(["path", "file_path", "filePath", "target", "target_file", "targetFile", "destination", "source", "directory", "dir"]);

/**
 * Chooses the option that matches the decision, preferring one-shot options.
 * @param {RequestPermissionRequest} request
 * @param {"allow" | "reject"} decision
 * @returns {RequestPermissionResponse}
 */
export function selectOption(request, decision) {
  const preferred = decision === "allow" ? ["allow_once", "allow_always"] : ["reject_once", "reject_always"];
  for (const kind of preferred) {
    const option = request.options.find((candidate) => candidate.kind === kind);
    if (option) return { outcome: { outcome: "selected", optionId: option.optionId } };
  }
  return { outcome: { outcome: "cancelled" } };
}

/**
 * Answers an ACP permission request according to the bridge's permission mode.
 * @param {PermissionMode} mode
 * @param {RequestPermissionRequest} request
 * @param {{ cwd: string, log?: Logger }} context
 * @returns {RequestPermissionResponse}
 */
export function decidePermission(mode, request, context) {
  const kind = request.toolCall.kind ?? "other";
  /** @type {"allow" | "reject"} */
  let decision;
  /** @type {string} */
  let reason;

  if (mode === "auto") {
    decision = "allow";
    reason = "auto mode approves every request";
  } else if (READ_KINDS.has(kind)) {
    decision = "allow";
    reason = `${kind} is read-only`;
  } else if (mode === "read-only") {
    decision = "reject";
    reason = `${kind} is not read-only`;
  } else {
    const outside = requestedPaths(request).filter((candidate) => !isInside(candidate, context.cwd));
    if (outside.length > 0) {
      decision = "reject";
      reason = `path outside workspace: ${outside.join(", ")}`;
    } else if (kind === "execute") {
      const escaping = escapingTokens(request.toolCall.rawInput, context.cwd);
      if (escaping.length > 0) {
        decision = "reject";
        reason = `command reaches outside workspace: ${escaping.join(" ")}`;
      } else {
        decision = "allow";
        reason = "command stays inside the workspace";
      }
    } else {
      decision = "allow";
      reason = `${kind} stays inside the workspace`;
    }
  }

  context.log?.debug(`permission ${decision}: ${reason} (${request.toolCall.title ?? request.toolCall.toolCallId})`);
  return selectOption(request, decision);
}

/**
 * Collects paths the tool call wants to touch.
 * @param {RequestPermissionRequest} request
 * @returns {string[]}
 */
function requestedPaths(request) {
  /** @type {string[]} */
  const paths = [];
  for (const location of request.toolCall.locations ?? []) {
    if (location.path) paths.push(location.path);
  }
  paths.push(...pathsFromValue(request.toolCall.rawInput, 0));
  return paths;
}

/**
 * @param {unknown} value
 * @param {number} depth
 * @returns {string[]}
 */
function pathsFromValue(value, depth) {
  if (depth > 3 || value === null || typeof value !== "object") return [];
  /** @type {string[]} */
  const paths = [];
  if (Array.isArray(value)) {
    for (const item of value) paths.push(...pathsFromValue(item, depth + 1));
    return paths;
  }
  for (const [key, item] of Object.entries(value)) {
    if (typeof item === "string" && PATH_KEYS.has(key)) paths.push(item);
    else if (typeof item === "object" && item !== null) paths.push(...pathsFromValue(item, depth + 1));
  }
  return paths;
}

/**
 * @param {string} candidate
 * @param {string} cwd
 * @returns {boolean}
 */
function isInside(candidate, cwd) {
  if (candidate.length === 0) return true;
  /** @type {string} */
  let expanded = candidate;
  if (candidate === "~" || candidate.startsWith("~/")) {
    expanded = path.join(os.homedir(), candidate.slice(1));
  } else if (candidate.startsWith("~")) {
    // "~user/..." expands to another user's home in a shell, never inside cwd.
    return false;
  }
  const resolved = path.isAbsolute(expanded) ? path.resolve(expanded) : path.resolve(cwd, expanded);
  const relative = path.relative(path.resolve(cwd), resolved);
  return relative === "" || (relative !== ".." && !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative));
}

/**
 * Finds command tokens that would reach outside the workspace.
 * Best effort: this is a guardrail, not a sandbox.
 * @param {unknown} rawInput
 * @param {string} cwd
 * @returns {string[]}
 */
function escapingTokens(rawInput, cwd) {
  if (rawInput === null || typeof rawInput !== "object") return [];
  const command = /** @type {{ command?: unknown }} */ (rawInput).command;
  /** @type {string[]} */
  const tokens = Array.isArray(command)
    ? command.map((token) => String(token))
    : typeof command === "string"
      ? command.split(/\s+/)
      : [];
  /** @type {string[]} */
  const escaping = [];
  for (const token of tokens) {
    const clean = token.replace(/^['"]|['"]$/g, "");
    if (!clean.includes("/") && !clean.startsWith("~")) continue;
    if (!clean.startsWith("/") && !clean.startsWith("~") && !clean.includes("..")) continue;
    if (!isInside(clean, cwd)) escaping.push(clean);
  }
  return escaping;
}