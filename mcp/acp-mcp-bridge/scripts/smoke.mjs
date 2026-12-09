import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { getDefaultEnvironment, StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const target = process.argv[2];
const transport = new StdioClientTransport({
  command: process.execPath,
  args: ["./bin/acp-mcp-bridge.js", "--target", target, "--permission-mode", "read-only", "--timeout", "90", "--log-level", "warn"],
  env: getDefaultEnvironment(),
  cwd: process.cwd(),
  stderr: "pipe",
});
/** @type {import("node:stream").Readable | null} */ (transport.stderr)?.pipe(process.stderr);
const client = new Client({ name: "smoke", version: "0.0.0" });
await client.connect(transport);
try {
  const result = await client.callTool({
    name: "delegate_task",
    arguments: { prompt: "Reply with exactly one short sentence: pong from the delegated agent." },
  });
  console.log(JSON.stringify(result, null, 2).slice(0, 4000));
} finally {
  await client.close();
}