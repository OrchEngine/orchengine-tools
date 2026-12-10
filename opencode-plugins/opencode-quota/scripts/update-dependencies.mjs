import { execFileSync } from "node:child_process";
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual } from "node:util";

const script = fileURLToPath(import.meta.url);
const registry = "https://registry.npmjs.org/";
const stableVersion = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;

function compare(left, right) {
  const [lMajor, lMinor, lPatch] = left.split(".").map(Number);
  const [rMajor, rMinor, rPatch] = right.split(".").map(Number);
  return lMajor - rMajor || lMinor - rMinor || lPatch - rPatch;
}

function compatible(current, candidate) {
  const [currentMajor, currentMinor] = current.split(".");
  const [major, minor] = candidate.split(".");
  return major === currentMajor && (major !== "0" || minor === currentMinor);
}

function groupFor(name) {
  if (name.startsWith("@opencode/")) return "@opencode";
  if (name === "@opentui/core" || name === "@opentui/solid") return "@opentui";
  return name;
}

export function chooseUpdates(pins, metadata) {
  const groups = new Map();
  for (const [name, current] of Object.entries(pins)) {
    if (!stableVersion.test(current)) throw new Error(`${name} must have an exact stable pin`);
    const { latest, versions } = metadata[name];
    if (!stableVersion.test(latest) || !Array.isArray(versions) || !versions.includes(latest)) {
      throw new Error(`${name}: npm did not return a consistent stable latest version`);
    }
    const candidates = new Set(versions.filter((version) =>
      stableVersion.test(version) && compatible(current, version) &&
      compare(version, current) >= 0 && compare(version, latest) <= 0
    ));
    const group = groupFor(name);
    const entries = groups.get(group) ?? [];
    entries.push({ name, current, candidates });
    groups.set(group, entries);
  }

  const updates = {};
  for (const entries of groups.values()) {
    const [first] = entries;
    const candidates = [...first.candidates].filter((version) =>
      entries.every(({ candidates }) => candidates.has(version))
    );
    const newest = candidates.sort(compare).at(-1);
    if (!newest) continue;
    for (const { name, current } of entries) {
      if (newest !== current) updates[name] = newest;
    }
  }
  return updates;
}

function npm(args, cwd) {
  return execFileSync("npm", [...args, `--registry=${registry}`], {
    cwd, encoding: "utf8", timeout: 180_000, stdio: ["ignore", "pipe", "inherit"],
  });
}

function updateDependencies(dir) {
  const manifestPath = join(dir, "package.json");
  const lockPath = join(dir, "package-lock.json");
  const check = (path) =>
    execFileSync(process.execPath, [join(dirname(script), "check-lock.mjs"), path], { stdio: "inherit" });
  check(lockPath);
  const manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
  const pins = { ...manifest.dependencies, ...manifest.devDependencies };
  const work = mkdtempSync(join(tmpdir(), "quota-dependencies-"));
  try {
    const metadata = {};
    for (const name of Object.keys(pins)) {
      if (!/^(@[a-z0-9][a-z0-9._-]*\/)?[a-z0-9][a-z0-9._-]*$/.test(name)) {
        throw new Error(`Invalid direct dependency name: ${name}`);
      }
      const result = JSON.parse(npm(["view", name, "versions", "dist-tags", "--json", "--prefer-online"], work));
      metadata[name] = { latest: result["dist-tags"]?.latest, versions: result.versions };
    }
    const updates = chooseUpdates(pins, metadata);
    for (const field of ["dependencies", "devDependencies"]) {
      for (const name of Object.keys(manifest[field] ?? {})) {
        if (!Object.hasOwn(updates, name)) continue;
        const next = updates[name];
        console.log(`${name}: ${manifest[field][name]} -> ${next}`);
        manifest[field][name] = next;
      }
    }
    const nextManifest = join(work, "package.json");
    const nextLock = join(work, "package-lock.json");
    if (Object.keys(updates).length) {
      writeFileSync(nextManifest, `${JSON.stringify(manifest, null, 2)}\n`);
    } else {
      copyFileSync(manifestPath, nextManifest);
    }
    copyFileSync(lockPath, nextLock);
    // Direct pins stay exact; refresh the transitive versions allowed by the graph.
    npm(["update", "--package-lock-only", "--ignore-scripts", "--no-audit", "--no-fund", "--prefer-online"], work);
    check(nextLock);
    const { packages } = JSON.parse(readFileSync(nextLock, "utf8"));
    for (const field of ["dependencies", "devDependencies"]) {
      if (!isDeepStrictEqual(packages[""][field] ?? {}, manifest[field] ?? {})) {
        throw new Error(`Resolved lockfile does not preserve ${field}`);
      }
    }
    for (const [name, version] of Object.entries({ ...pins, ...updates })) {
      if (packages[`node_modules/${name}`]?.version !== version) {
        throw new Error(`Resolved lockfile does not install ${name}@${version} at the root`);
      }
    }
    for (const [source, target] of [[nextManifest, manifestPath], [nextLock, lockPath]]) {
      if (!readFileSync(source).equals(readFileSync(target))) copyFileSync(source, target);
    }
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}

if (process.argv[1] && resolve(process.argv[1]) === script) {
  updateDependencies(join(dirname(script), ".."));
}
