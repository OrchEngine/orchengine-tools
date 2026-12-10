#!/usr/bin/env node
// @ts-check

import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { parseConfig, USAGE } from "./config.js";
import { createLogger } from "./log.js";
import { SessionManager } from "./session-manager.js";
import { createMcpServer } from "./mcp-server.js";

const VERSION = "0.1.0";

/**
 * Starts the MCP stdio server.
 * @param {{ presetTarget?: string, argv?: string[], env?: NodeJS.ProcessEnv }} [options]
 * @returns {Promise<void>}
 */
export async function main(options = {}) {
  const argv = options.argv ?? process.argv.slice(2);
  const env = options.env ?? process.env;

  /** @type {import("./config.js").BridgeConfig} */
  let config;
  try {
    config = parseConfig(argv, env, { defaultTarget: options.presetTarget });
  } catch (cause) {
    process.stderr.write(`${cause instanceof Error ? cause.message : String(cause)}\n\n${USAGE}\n`);
    process.exitCode = 2;
    return;
  }
  if (config.help) {
    process.stderr.write(`${USAGE}\n`);
    return;
  }
  if (config.version) {
    process.stderr.write(`acp-mcp-bridge ${VERSION}\n`);
    return;
  }

  const log = createLogger(config.logLevel);
  const manager = new SessionManager(config, log);
  const server = createMcpServer({ manager, config, log });

  let shuttingDown = false;
  /**
   * @param {string} reason
   * @param {number} [exitCode]
   */
  const shutdown = async (reason, exitCode = 0) => {
    if (shuttingDown) return;
    shuttingDown = true;
    log.info(`shutting down (${reason})`);
    await manager.closeAll();
    process.exit(exitCode);
  };
  process.on("SIGINT", () => void shutdown("SIGINT"));
  process.on("SIGTERM", () => void shutdown("SIGTERM"));
  process.on("uncaughtException", (error) => {
    log.error("uncaught exception", error);
    void shutdown("uncaughtException", 1);
  });
  process.on("unhandledRejection", (reason) => log.error("unhandled rejection", reason));

  const transport = new StdioServerTransport();
  // The SDK transport does not watch stdin for EOF, so listen here: when the
  // host closes the pipe, shut down (killing delegated workers) and exit.
  process.stdin.on("end", () => void shutdown("stdin closed"));
  process.stdin.on("close", () => void shutdown("stdin closed"));
  transport.onclose = () => {
    void shutdown("transport closed");
  };
  try {
    await server.connect(transport);
  } catch (cause) {
    log.error("failed to connect MCP transport", cause);
    await manager.closeAll();
    process.exit(1);
  }
  log.info(
    `serving MCP on stdio (target: ${config.target}; permission: ${config.permissionMode}; depth: ${config.currentDepth}/${config.maxDepth})`,
  );
}