#!/usr/bin/env bun
// Diff the `no-deprecated` table against the installed Zig standard library.
//
// The rule carries a curated table of Zig 0.17.1 deprecations; this checker
// re-reads the `lib/std` deprecation comments so a Zig bump fails loudly
// instead of leaving the table stale.
//
// Usage:
//   tasks/deprecations-check.ts [--std-dir <path>]
//
// Exits 0 when the table covers every deprecated std declaration, 1 otherwise.

import { existsSync, readdirSync, readFileSync, realpathSync, statSync } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";

const repo = resolve(import.meta.dir, "..");
const ruleFile = join(repo, "zlint_rules/no_deprecated.zig");

function stdDir(): string {
  const args = process.argv.slice(2);
  const flag = args.indexOf("--std-dir");
  if (flag >= 0 && args[flag + 1]) return resolve(args[flag + 1]);
  if (process.env.ZIG_STD_DIR) return resolve(process.env.ZIG_STD_DIR);

  // Ask `zig env` first: it reports the real `std_dir`, and the layout differs
  // by install. Homebrew keeps std in `lib/zig/std`, the release tarball CI
  // uses keeps it in `lib/std`.
  const zig = Bun.which("zig");
  if (!zig) {
    console.error("deprecations-check: `zig` not found; pass --std-dir");
    process.exit(2);
  }
  const exe = realpathSync(zig);
  const env = Bun.spawnSync([exe, "env"], { stderr: "ignore", stdout: "pipe" });
  const reported = /\.std_dir = "([^"]+)"/.exec(env.stdout.toString())?.[1];
  if (reported && existsSync(join(reported, "std.zig"))) return resolve(reported);

  for (const candidate of [
    join(dirname(exe), "lib", "zig", "std"),
    join(dirname(exe), "..", "lib", "zig", "std"),
    join(dirname(exe), "lib", "std"),
    join(dirname(exe), "..", "lib", "std"),
  ]) {
    if (existsSync(join(candidate, "std.zig"))) return resolve(candidate);
  }
  console.error(`deprecations-check: no std dir found for ${exe}; pass --std-dir`);
  process.exit(2);
}

type Decl = { path: string; doc: string; where: string };

const declRe =
  /^\s*(?:pub\s+)?(?:inline\s+)?(?:extern\s+)?(const|fn|var|usingnamespace)\s+(@?"[^"]+"|@?[A-Za-z_][A-Za-z0-9_]*)/;
const containerRe =
  /^\s*(?:pub\s+)?const\s+(@?"[^"]+"|@?[A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?:extern\s+)?(struct|enum|union|opaque)\b/;
const compileErrorRe =
  /^\s*pub\s+const\s+(@?"[^"]+"|@?[A-Za-z_][A-Za-z0-9_]*)\s*=\s*@compileError\(\s*"([^"]*)"/;

/// Remove comments and string/char literals so braces and `pub` stay honest.
function stripLine(line: string): string {
  let out = "";
  let i = 0;
  let inString = false;
  let inChar = false;
  while (i < line.length) {
    const c = line[i]!;
    if (inString) {
      if (c === "\\") { i += 2; continue; }
      if (c === '"') inString = false;
      i++;
      continue;
    }
    if (inChar) {
      if (c === "\\") { i += 2; continue; }
      if (c === "'") inChar = false;
      i++;
      continue;
    }
    if (c === '"') { inString = true; i++; continue; }
    if (c === "'") { inChar = true; i++; continue; }
    if (c === "/" && line[i + 1] === "/") break;
    out += c;
    i++;
  }
  return out;
}

function modulePath(root: string, file: string): string {
  const rel = relative(root, file).replace(/\.zig$/, "");
  return rel === "std" ? "" : rel.split("/").join(".");
}

function unquote(name: string): string {
  return name.replace(/^@?"|"$/g, "");
}

// Zig does not own the C/Linux header annotations, and `std.Build` modules are
// reached through their public re-exports rather than the file layout, so the
// extractor walks only declarations it can name from `std`.
function isZigApi(path: string): boolean {
  return !path.startsWith("c.") && !path.startsWith("os.linux.");
}

function extract(root: string): Decl[] {
  const files: string[] = [];
  const walk = (dir: string) => {
    for (const entry of readdirSync(dir)) {
      const p = join(dir, entry);
      if (statSync(p).isDirectory()) walk(p);
      else if (entry.endsWith(".zig")) files.push(p);
    }
  };
  walk(root);

  const found = new Map<string, Decl>();

  for (const file of files) {
    const lines = readFileSync(file, "utf8").split("\n");
    const containers: { name: string; depth: number }[] = [];
    let depth = 0;
    let docs: string[] | null = null;
    let docLine = 0;

    const record = (name: string, doc: string, line: number) => {
      const parts = [
        modulePath(root, file),
        ...containers.map((c) => c.name),
        unquote(name),
      ].filter(Boolean);
      const path = parts.join(".");
      if (!isZigApi(path)) return;
      if (/default initialization/i.test(doc)) return;
      if (!/deprecat/i.test(doc)) return;
      if (!found.has(path)) {
        found.set(path, { path, doc, where: `${relative(root, file)}:${line}` });
      }
    };

    for (let i = 0; i < lines.length; i++) {
      const raw = lines[i]!;
      const trimmed = raw.trim();

      if (trimmed.startsWith("///")) {
        if (!docs) { docs = []; docLine = i + 1; }
        docs.push(trimmed.slice(3).trim());
        continue;
      }
      if (trimmed === "" || trimmed.startsWith("//!")) continue;

      const stripped = stripLine(raw);

      // `pub const X = @compileError("deprecated ...")` has no doc comment.
      // Match the raw line: stripping would drop the message literal.
      const compileError = compileErrorRe.exec(raw);
      if (compileError) record(compileError[1]!, compileError[2]!, i + 1);

      if (docs) {
        const doc = docs.join(" ");
        const container = containerRe.exec(stripped);
        const decl = declRe.exec(stripped);
        const name = container?.[1] ?? decl?.[2];
        if (name) record(name, doc, docLine);
        docs = null;
      }

      const container = containerRe.exec(stripped);
      let open = 0;
      let close = 0;
      for (const ch of stripped) {
        if (ch === "{") open++;
        else if (ch === "}") close++;
      }
      if (container && open > 0) {
        containers.push({ name: unquote(container[1]!), depth: depth + 1 });
      }
      depth += open - close;
      while (containers.length > 0 && containers[containers.length - 1]!.depth > depth) {
        containers.pop();
      }
    }
  }

  return [...found.values()].sort((a, b) => a.path.localeCompare(b.path));
}

function table(): { paths: Set<string>; members: Set<string> } {
  const source = readFileSync(ruleFile, "utf8");
  const paths = new Set<string>();
  const members = new Set<string>();

  const deprecations = source.split("const deprecations = [_]Deprecation{")[1]?.split("};")[0] ?? "";
  for (const m of deprecations.matchAll(/\.path = "([^"]+)"/g)) paths.add(m[1]!);

  const memberBlock = source.split("const members = [_]MemberDeprecation{")[1]?.split("};")[0] ?? "";
  for (const m of memberBlock.matchAll(/\.name = "([^"]+)"/g)) members.add(m[1]!);

  return { paths, members };
}

function main(): void {
  const root = stdDir();
  const extracted = extract(root);
  const { paths, members } = table();

  const missing = extracted.filter((d) => {
    if (paths.has(d.path)) return false;
    return !members.has(d.path.slice(d.path.lastIndexOf(".") + 1));
  });
  const known = new Set(extracted.map((d) => d.path));
  const stale = [...paths].filter((p) => !known.has(p)).sort();

  for (const d of missing) {
    console.log(`missing  ${d.path}  (${d.where})\n         ${d.doc}`);
  }
  for (const p of stale) {
    console.log(`stale    ${p}  (not deprecated in this std)`);
  }

  if (missing.length === 0 && stale.length === 0) {
    console.log(`deprecations-check: ${extracted.length} deprecated declarations covered`);
    return;
  }
  console.error(
    `deprecations-check: ${missing.length} missing, ${stale.length} stale in ${ruleFile}`,
  );
  process.exit(1);
}

main();
