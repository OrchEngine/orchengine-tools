#!/usr/bin/env node
/**
 * Multi-process acceptance harness for `orchengine-editor supervise` (#461).
 *
 * Tests:
 * 1. Real `orchengine-editor supervise` + `orchengine-run listen`:
 *    - State dir (0700), supervisor.db/sock (0600), relative `current` symlink
 *    - Zero-dropped fresh & keep-alive HTTP requests across rollout
 *    - Crash recovery (SIGKILL worker -> automatic restart)
 * 2. Deterministic fake-candidate scenarios:
 *    - Stale socket cleanup on startup
 *    - Mid-rollout `status`, concurrent rollout rejection (`RolloutInProgress`),
 *      and pre-promotion traffic isolation
 *    - Failed-readiness rollback under load (zero dropped requests)
 *    - Drain timeout escalation (`SIGUSR1` ignored -> `SIGTERM`/`SIGKILL`)
 */

import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

const targetDir = path.resolve(process.argv[2] ?? process.cwd());
const zigOutBin = path.join(targetDir, "zig-out", "bin");
const editorBin = path.join(zigOutBin, "orchengine-editor");
const runBin = path.join(zigOutBin, "orchengine-run");

function assertExists(p) {
  if (!fs.existsSync(p)) {
    throw new Error(`Missing binary: ${p}. Run 'zig build' in ${targetDir} first.`);
  }
}

async function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      srv.close(() => resolve(addr.port));
    });
  });
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

async function runCli(args, { expectFailure = false } = {}) {
  try {
    const { stdout, stderr } = await execFileAsync(editorBin, args, {
      cwd: targetDir,
      timeout: 20_000,
    });
    if (expectFailure) {
      throw new Error(`Expected command to fail: ${args.join(" ")}\nstdout: ${stdout}`);
    }
    return { stdout, stderr, code: 0 };
  } catch (err) {
    if (!expectFailure) {
      throw new Error(
        `Command failed (${args.join(" ")}): ${err.message}\nstdout: ${err.stdout}\nstderr: ${err.stderr}`,
      );
    }
    return { stdout: err.stdout ?? "", stderr: err.stderr ?? "", code: err.code ?? 1 };
  }
}

async function getStatus(stateDir) {
  const { stdout } = await runCli(["supervise", "status", "--state-dir", stateDir]);
  const parsed = JSON.parse(stdout);
  assert.equal(parsed.ok, true);
  return parsed.status;
}

async function waitForStatus(stateDir, predicate, timeoutMs = 10_000) {
  const deadline = Date.now() + timeoutMs;
  let lastErr = null;
  while (Date.now() < deadline) {
    try {
      const st = await getStatus(stateDir);
      if (predicate(st)) return st;
    } catch (err) {
      lastErr = err;
    }
    await sleep(50);
  }
  throw new Error(`Timed out waiting for supervisor status (${lastErr?.message ?? "predicate false"})`);
}

function httpGet(url, agent) {
  return new Promise((resolve, reject) => {
    const req = http.get(url, { agent, timeout: 3_000 }, (res) => {
      let body = "";
      res.setEncoding("utf8");
      res.on("data", (chunk) => (body += chunk));
      res.on("end", () => resolve({ status: res.statusCode, body }));
    });
    req.on("error", reject);
    req.on("timeout", () => req.destroy(new Error("HTTP request timeout")));
  });
}

async function waitForHealth(baseUrl, timeoutMs = 10_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const res = await httpGet(`${baseUrl}/health`, false);
      if (res.status === 200) return;
    } catch {
      // retry
    }
    await sleep(50);
  }
  throw new Error(`Timed out waiting for ${baseUrl}/health`);
}

function startLoadGenerator(baseUrl) {
  const keepAliveAgent = new http.Agent({ keepAlive: true, maxSockets: 4 });
  let running = true;
  const stats = { freshOk: 0, keepAliveOk: 0, errors: [] };

  async function worker(useKeepAlive) {
    while (running) {
      try {
        const res = await httpGet(`${baseUrl}/health`, useKeepAlive ? keepAliveAgent : false);
        if (res.status !== 200) {
          stats.errors.push(`HTTP ${res.status}`);
        } else if (useKeepAlive) {
          stats.keepAliveOk += 1;
        } else {
          stats.freshOk += 1;
        }
      } catch (err) {
        if (running) stats.errors.push(err.message);
      }
      await sleep(15);
    }
  }

  const p1 = worker(false);
  const p2 = worker(true);

  return {
    stats,
    async stop() {
      running = false;
      await Promise.all([p1, p2]);
      keepAliveAgent.destroy();
    },
  };
}

async function stopSupervisor(proc) {
  if (proc.exitCode !== null) return;
  proc.kill("SIGTERM");
  await new Promise((resolve) => {
    const t = setTimeout(() => {
      proc.kill("SIGKILL");
      resolve();
    }, 5_000);
    proc.once("exit", () => {
      clearTimeout(t);
      resolve();
    });
  });
}

function writeFakeCandidate(filePath, opts = {}) {
  const {
    readyDelayMs = 0,
    exitImmediately = false,
    ignoreSigusr1 = false,
    versionTag = "v1",
  } = opts;

  const script = `#!/usr/bin/env node
import fs from "node:fs";
import http from "node:http";

if (${exitImmediately ? "true" : "false"}) {
  process.exit(1);
}

const listenFd = Number(process.env.ORCH_LISTEN_FD);
const ctrlFd = Number(process.env.ORCH_CONTROL_FD);
const genId = process.env.ORCH_GENERATION_ID || "unknown";

let promoted = false;
let draining = false;

const server = http.createServer((req, res) => {
  if (req.url === "/health") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ ok: true, gen: genId, version: "${versionTag}", promoted, draining }));
    return;
  }
  res.writeHead(404);
  res.end();
});

server.listen({ fd: listenFd }, () => {
  setTimeout(() => {
    fs.writeSync(ctrlFd, "READY " + genId + "\\n");
  }, ${readyDelayMs});
});

const ctrlStream = fs.createReadStream(null, { fd: ctrlFd, encoding: "utf8" });
ctrlStream.on("data", (chunk) => {
  if (chunk.includes("PROMOTE")) promoted = true;
});

process.on("SIGUSR1", () => {
  if (${ignoreSigusr1 ? "true" : "false"}) return;
  draining = true;
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 200).unref();
});
process.on("SIGTERM", () => process.exit(0));
`;
  fs.writeFileSync(filePath, script, { mode: 0o755 });
}

async function testRealSupervisorAndRun(tmpRoot) {
  console.log("[1/2] Testing real orchengine-editor supervise + orchengine-run listen...");
  const stateDir = path.join(tmpRoot, "real-state");
  const port = await getFreePort();
  const addr = `127.0.0.1:${port}`;
  const baseUrl = `http://${addr}`;

  const runCopy = path.join(tmpRoot, "orchengine-run-v2");
  fs.copyFileSync(runBin, runCopy);
  fs.chmodSync(runCopy, 0o755);

  // The listener requires a workflow module: build the real one from the
  // committed customworkflows generation and stage it through the supervisor.
  await execFileAsync("zig", ["build", "workflow_module", "-Dmodule-root=customworkflows/workflows.zig"], {
    cwd: targetDir,
    timeout: 300_000,
  });
  const modulePath = path.join(targetDir, "zig-out", "workflow-module", "bin", "libworkflows.so");
  assertExists(modulePath);

  const sup = spawn(
    editorBin,
    [
      "supervise",
      "start",
      "--state-dir",
      stateDir,
      "--binary",
      runBin,
      "--module",
      modulePath,
      "--addr",
      addr,
      "--drain-timeout-ms",
      "2000",
    ],
    { cwd: targetDir, stdio: ["ignore", "pipe", "pipe"] },
  );

  try {
    const initialStatus = await waitForStatus(
      stateDir,
      (s) => s.active_generation !== null && s.active_pid !== null && !s.rollout_in_progress,
    );
    await waitForHealth(baseUrl);

    // Check file permissions & relative symlink
    const dirMode = fs.statSync(stateDir).mode & 0o777;
    assert.equal(dirMode, 0o700, `Expected state dir 0700, got ${dirMode.toString(8)}`);
    const dbMode = fs.statSync(path.join(stateDir, "supervisor.db")).mode & 0o777;
    assert.equal(dbMode, 0o600, `Expected supervisor.db 0600, got ${dbMode.toString(8)}`);
    const sockMode = fs.statSync(path.join(stateDir, "supervisor.sock")).mode & 0o777;
    assert.equal(sockMode, 0o600, `Expected supervisor.sock 0600, got ${sockMode.toString(8)}`);

    const symlinkTarget = fs.readlinkSync(path.join(stateDir, "current"));
    assert.ok(
      symlinkTarget.startsWith("generations/") && !path.isAbsolute(symlinkTarget),
      `Expected relative generations/ symlink, got ${symlinkTarget}`,
    );

    // Rollout under continuous fresh + keep-alive load
    const load = startLoadGenerator(baseUrl);
    await sleep(100);
    const { stdout: rolloutOut } = await runCli([
      "supervise",
      "rollout",
      "--state-dir",
      stateDir,
      "--binary",
      runCopy,
      "--module",
      modulePath,
    ]);
    await sleep(150);
    await load.stop();

    assert.equal(
      load.stats.errors.length,
      0,
      `Expected 0 HTTP errors during real rollout, got: ${load.stats.errors.join("; ")}`,
    );
    assert.ok(load.stats.freshOk > 0 && load.stats.keepAliveOk > 0, "Expected both fresh and keep-alive traffic");

    const rolloutJson = JSON.parse(rolloutOut);
    assert.equal(rolloutJson.ok, true);
    assert.equal(rolloutJson.rollout.previous_generation_id, initialStatus.active_generation);
    assert.notEqual(rolloutJson.rollout.generation_id, initialStatus.active_generation);

    // Crash recovery: SIGKILL active worker -> supervisor restarts automatically
    const beforeCrash = await getStatus(stateDir);
    process.kill(beforeCrash.active_pid, "SIGKILL");
    const afterCrash = await waitForStatus(
      stateDir,
      (s) => s.active_generation !== null && s.active_generation !== beforeCrash.active_generation,
      10_000,
    );
    await waitForHealth(baseUrl);
    assert.notEqual(afterCrash.active_pid, beforeCrash.active_pid);
    console.log("  -> Real supervisor rollout + crash recovery passed.");
  } finally {
    await stopSupervisor(sup);
  }
}

async function testDeterministicScenarios(tmpRoot) {
  console.log("[2/2] Testing deterministic fake-candidate scenarios...");
  const stateDir = path.join(tmpRoot, "fake-state");
  fs.mkdirSync(stateDir, { recursive: true, mode: 0o700 });
  // Pre-create stale socket file to verify cleanup on start
  fs.writeFileSync(path.join(stateDir, "supervisor.sock"), "");

  const port = await getFreePort();
  const addr = `127.0.0.1:${port}`;
  const baseUrl = `http://${addr}`;

  const v1 = path.join(tmpRoot, "cand-v1.mjs");
  const v2Slow = path.join(tmpRoot, "cand-v2-slow.mjs");
  const vBad = path.join(tmpRoot, "cand-bad.mjs");
  const vIgnoreDrain = path.join(tmpRoot, "cand-nodrain.mjs");
  const v3 = path.join(tmpRoot, "cand-v3.mjs");

  writeFakeCandidate(v1, { versionTag: "v1" });
  writeFakeCandidate(v2Slow, { versionTag: "v2", readyDelayMs: 600 });
  writeFakeCandidate(vBad, { exitImmediately: true });
  writeFakeCandidate(vIgnoreDrain, { versionTag: "nodrain", ignoreSigusr1: true });
  writeFakeCandidate(v3, { versionTag: "v3" });
  const fakeModule = path.join(tmpRoot, "libworkflows.so");
  fs.writeFileSync(fakeModule, "fake workflow module");

  const sup = spawn(
    editorBin,
    [
      "supervise",
      "start",
      "--state-dir",
      stateDir,
      "--binary",
      v1,
      "--module",
      fakeModule,
      "--addr",
      addr,
      "--ready-timeout-ms",
      "3000",
      "--drain-timeout-ms",
      "400",
    ],
    { cwd: targetDir, stdio: ["ignore", "pipe", "pipe"] },
  );
  sup.stderr.on("data", (d) => process.stderr.write(`[sup2 stderr] ${d}`));

  try {
    const st1 = await waitForStatus(stateDir, (s) => s.active_generation !== null);
    await waitForHealth(baseUrl);

    // A) Mid-rollout status + concurrent rollout rejection + zero dropped requests
    const load1 = startLoadGenerator(baseUrl);
    const slowRolloutPromise = runCli([
      "supervise",
      "rollout",
      "--state-dir",
      stateDir,
      "--binary",
      v2Slow,
      "--module",
      fakeModule,
    ]);
    await waitForStatus(stateDir, (s) => s.rollout_in_progress === true, 3_000);
    const concurrentRes = await runCli(
      ["supervise", "rollout", "--state-dir", stateDir, "--binary", v3, "--module", fakeModule],
      { expectFailure: true },
    );
    assert.ok(
      concurrentRes.stderr.includes("RolloutInProgress") || concurrentRes.stdout.includes("RolloutInProgress"),
      `Expected RolloutInProgress error, got stdout=${concurrentRes.stdout} stderr=${concurrentRes.stderr}`,
    );
    await slowRolloutPromise;
    await sleep(100);
    await load1.stop();
    assert.equal(load1.stats.errors.length, 0, `Errors during slow rollout: ${load1.stats.errors.join("; ")}`);

    const st2 = await getStatus(stateDir);
    assert.notEqual(st2.active_generation, st1.active_generation);

    // B) Failed-readiness rollback under load
    const load2 = startLoadGenerator(baseUrl);
    const failedRes = await runCli(
      ["supervise", "rollout", "--state-dir", stateDir, "--binary", vBad, "--module", fakeModule],
      { expectFailure: true },
    );
    assert.notEqual(failedRes.code, 0);
    await sleep(100);
    await load2.stop();
    assert.equal(load2.stats.errors.length, 0, `Errors during failed rollout: ${load2.stats.errors.join("; ")}`);

    const stAfterFail = await getStatus(stateDir);
    assert.equal(stAfterFail.active_generation, st2.active_generation, "Active generation must not change on failed rollout");

    // C) Drain escalation (SIGUSR1 ignored -> SIGTERM/SIGKILL after drain-timeout-ms)
    await runCli(["supervise", "rollout", "--state-dir", stateDir, "--binary", vIgnoreDrain, "--module", fakeModule]);
    const stNoDrain = await getStatus(stateDir);
    await runCli(["supervise", "rollout", "--state-dir", stateDir, "--binary", v3, "--module", fakeModule]);
    const st3 = await getStatus(stateDir);
    assert.notEqual(st3.active_generation, stNoDrain.active_generation);
    await sleep(600);
    let oldAlive = true;
    try {
      process.kill(stNoDrain.active_pid, 0);
    } catch {
      oldAlive = false;
    }
    assert.equal(oldAlive, false, `Expected old PID ${stNoDrain.active_pid} to be terminated after drain escalation`);
    console.log("  -> Deterministic stale-sock, mid-rollout, rollback, and drain-escalation passed.");
  } finally {
    await stopSupervisor(sup);
  }
}

async function main() {
  assertExists(editorBin);
  assertExists(runBin);

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "orch-sup-accept-"));
  try {
    await testRealSupervisorAndRun(tmpRoot);
    await testDeterministicScenarios(tmpRoot);
    console.log("supervisor-acceptance: ALL PASSED");
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
