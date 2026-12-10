import { readFileSync } from "node:fs";

const path = process.argv[2] ?? new URL("../package-lock.json", import.meta.url);
const lock = JSON.parse(readFileSync(path, "utf8"));
if (lock.lockfileVersion !== 3 || !lock.packages?.[""]) {
  throw new Error("Expected an npm v3 lockfile with a root package");
}

const failures = [];
for (const [location, entry] of Object.entries(lock.packages)) {
  if (location === "") continue;
  const fromNpm =
    typeof entry.resolved === "string" &&
    /^https:\/\/registry\.npmjs\.org\/[^?#\s\\]+\.tgz$/.test(entry.resolved);
  const hasIntegrity =
    typeof entry.integrity === "string" &&
    /^sha512-[A-Za-z0-9+/]{86}==$/.test(entry.integrity);
  if (entry.link || !fromNpm || !hasIntegrity) {
    failures.push(location);
  }
}

if (failures.length) {
  throw new Error(`Expected SHA-512-pinned npm registry tarballs:\n${failures.join("\n")}`);
}
