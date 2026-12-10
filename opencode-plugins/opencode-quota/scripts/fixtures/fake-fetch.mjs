// Fixture fetch: replaces globalThis.fetch in the harness and (via
// NODE_OPTIONS=--import) in CLI child processes. No real network is used:
// known fixture hosts answer from fixture files, everything else fails like
// an offline network error. Requests are logged (URL + whether an
// Authorization header was present, never its value) to FAKE_STATE_DIR.
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const dataDir = process.env.FIXTURE_DATA_DIR;
const stateDir = process.env.FAKE_STATE_DIR;

function log(line) {
  if (!stateDir) return;
  try {
    appendFileSync(join(stateDir, "fetch.log"), `${line}\n`);
  } catch {
    // Logging must never break a fixture reply.
  }
}

function bumpCounter(name) {
  if (!stateDir) return 0;
  const file = join(stateDir, name);
  let n = 0;
  try {
    if (existsSync(file)) n = Number.parseInt(readFileSync(file, "utf8"), 10) || 0;
  } catch {
    n = 0;
  }
  n += 1;
  try {
    writeFileSync(file, String(n));
  } catch {
    // counters are best-effort
  }
  return n;
}

function jsonResponse(body, status = 200) {
  return new Response(typeof body === "string" ? body : JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

function readFixture(name) {
  return readFileSync(join(dataDir, name), "utf8");
}

function hasAuthHeader(headers) {
  if (!headers) return false;
  if (typeof headers.get === "function") return headers.get("authorization") !== null;
  return Object.keys(headers).some((k) => k.toLowerCase() === "authorization");
}

globalThis.fetch = async (input, init = {}) => {
  const url = String(typeof input === "string" ? input : input?.url ?? input);
  const method = init?.method ?? input?.method ?? "GET";
  log(`${method} ${url} auth:${hasAuthHeader(init?.headers) ? "present" : "absent"}`);
  if (url.includes("daily-cloudcode-pa.googleapis.com")) {
    const mode = process.env.FAKE_AGY_HTTP_MODE || "ok";
    const n = bumpCounter("agy-http-calls");
    if (mode === "401-always" || (mode === "401-once" && n === 1)) {
      return jsonResponse({ error: "fixture unauthorized" }, 401);
    }
    if (mode === "empty") {
      return jsonResponse({});
    }
    return jsonResponse(readFixture("agy-quota-summary.json"));
  }
  if (url.includes("fixture.invalid")) {
    return jsonResponse(readFixture("custom-remote.json"));
  }
  throw new TypeError("fetch failed (fixture network disabled)");
};
