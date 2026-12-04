// Sync shell-command hooks authored inside OpenCode into agy CLI's native
// `.agents/hooks.json` so agy (spawned by this plugin in `agy acp` mode) runs
// them too.
//
// OpenCode plugin hooks are JavaScript callbacks; agy hooks are shell
// `command` strings. There is no OpenCode API to enumerate another plugin's
// registered JS hooks, so sync can only mirror shell-command hook definitions.
//
// Source : <workspace>/.opencode/agy-hooks.json   (you add/modify in OpenCode)
// Output : <workspace>/.agents/hooks.json         (agy reads this)
//
// Merge is non-destructive: pre-existing keys in `.agents/hooks.json` are
// preserved. Keys we inject are namespaced and tracked so they can be removed
// when removed from the source. When the source file is absent this is a no-op.

import fs from "node:fs"
import path from "node:path"

/** OpenCode-side source file, relative to workspace. */
export const AGY_HOOKS_SOURCE = ".opencode/agy-hooks.json"
/** agy CLI native hook file, relative to workspace. */
export const AGY_HOOKS_OUTPUT = ".agents/hooks.json"
/** Namespace prefix for keys injected by this plugin. */
export const MANAGED_PREFIX = "opencode-antigravity-acp:"
/** Sidecar tracking which keys this plugin injected, relative to workspace. */
export const MANAGED_LIST = ".agents/.opencode-antigravity-acp-managed.json"

export type AgyShellHook = {
  type: "command"
  command: string
  timeout?: number
}

export type AgyToolMatch = {
  matcher?: string
  hooks: AgyShellHook[]
}

export type AgyHookGroup = {
  enabled?: boolean
  SessionStart?: AgyShellHook[]
  PreInvocation?: AgyShellHook[]
  PostInvocation?: AgyShellHook[]
  Stop?: AgyShellHook[]
  PreToolUse?: AgyToolMatch[]
  PostToolUse?: AgyToolMatch[]
}

/** Source/output file shape: a map of group name -> hook group. */
export type AgyHooksFile = Record<string, AgyHookGroup>

export type SyncResult = {
  /** True if output was written (changed). */
  synced: boolean
  /** True if a source file was found. */
  hasSource: boolean
  /** Absolute output path. */
  output: string
  /** Keys injected by this plugin. */
  managed: string[]
}

function readJsonSafe(file: string): unknown {
  try {
    const raw = fs.readFileSync(file, "utf8")
    if (!raw.trim()) return undefined
    return JSON.parse(raw)
  } catch {
    return undefined
  }
}

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v)
}

/** Quote a path for a POSIX shell `cd`. */
function shellQuote(p: string): string {
  return `'${p.replace(/'/g, `'\''`)}'`
}

/**
 * agy runs hook `command` with shell cwd = `<workspace>/.agents`, NOT the
 * workspace root. Prefix `cd <workspace> &&` so workspace-root-relative paths
 * (e.g. `node .opencode/...`, `./scripts/...`) resolve; absolute paths still work.
 */
export function wrapHookCommand(command: string, workspace: string): string {
  if (command.trim() === "") return command
  return `cd ${shellQuote(workspace)} && ${command}`
}

/** Deep-clone a hook group, wrapping each `command` to run from the workspace root. */
function withWorkspaceCwd(group: AgyHookGroup, workspace: string): AgyHookGroup {
  const out: AgyHookGroup = { ...group }
  const wrapShell = (h: AgyShellHook): AgyShellHook => ({ ...h, command: wrapHookCommand(h.command, workspace) })
  if (out.SessionStart) out.SessionStart = out.SessionStart.map(wrapShell)
  if (out.PreInvocation) out.PreInvocation = out.PreInvocation.map(wrapShell)
  if (out.PostInvocation) out.PostInvocation = out.PostInvocation.map(wrapShell)
  if (out.Stop) out.Stop = out.Stop.map(wrapShell)
  if (out.PreToolUse) out.PreToolUse = out.PreToolUse.map((m) => ({ ...m, hooks: m.hooks.map(wrapShell) }))
  if (out.PostToolUse) out.PostToolUse = out.PostToolUse.map((m) => ({ ...m, hooks: m.hooks.map(wrapShell) }))
  return out
}

/** Read the OpenCode-side source hooks, or an empty object. */
export function readSourceHooks(workspace: string): AgyHooksFile {
  const parsed = readJsonSafe(path.join(workspace, AGY_HOOKS_SOURCE))
  return isPlainObject(parsed) ? (parsed as AgyHooksFile) : {}
}

/** Read existing agy output, or an empty object. */
function readOutputHooks(output: string): AgyHooksFile {
  const parsed = readJsonSafe(output)
  return isPlainObject(parsed) ? (parsed as AgyHooksFile) : {}
}

/** Read previously-managed key list, or empty. */
function readManagedList(file: string): string[] {
  const parsed = readJsonSafe(file)
  if (!Array.isArray(parsed)) return []
  return parsed.filter((k): k is string => typeof k === "string")
}

/** Atomic write: write temp then rename. */
function atomicWrite(file: string, contents: string): void {
  const dir = path.dirname(file)
  fs.mkdirSync(dir, { recursive: true })
  const tmp = path.join(dir, `.${path.basename(file)}.${process.pid}.tmp`)
  fs.writeFileSync(tmp, contents)
  fs.renameSync(tmp, file)
}

/**
 * Sync shell-command hooks from `.opencode/agy-hooks.json` into
 * `.agents/hooks.json` for agy CLI.
 *
 * - Source groups are injected under `opencode-antigravity-acp:<name>`.
 * - `command` is emitted as `cd <workspace> && <command>` because agy runs hooks from `<workspace>/.agents`.
 * - Existing non-managed keys are preserved.
 * - Previously-managed keys no longer in source are removed.
 * - No-op when source file is absent (does not create/modify output).
 */
export function syncAgyHooks(workspace: string): SyncResult {
  const sourceFile = path.join(workspace, AGY_HOOKS_SOURCE)
  const output = path.join(workspace, AGY_HOOKS_OUTPUT)
  const managedListFile = path.join(workspace, MANAGED_LIST)
  const hasSource = fs.existsSync(sourceFile)

  if (!hasSource) {
    // Clean up any previously injected keys, then stop.
    const prevManaged = readManagedList(managedListFile)
    if (prevManaged.length > 0 && fs.existsSync(output)) {
      const existing = readOutputHooks(output)
      for (const key of prevManaged) delete existing[key]
      atomicWrite(output, `${JSON.stringify(existing, null, 2)}\n`)
      try { fs.rmSync(managedListFile) } catch { /* ignore */ }
      return { synced: true, hasSource: false, output, managed: [] }
    }
    return { synced: false, hasSource: false, output, managed: [] }
  }

  const source = readSourceHooks(workspace)
  const existing = readOutputHooks(output)
  const prevManaged = readManagedList(managedListFile)

  // Remove keys we injected previously; preserve everything else.
  const next: AgyHooksFile = { ...existing }
  for (const key of prevManaged) delete next[key]

  // Inject current source groups under a managed namespace.
  const managed: string[] = []
  for (const [name, group] of Object.entries(source)) {
    if (!isPlainObject(group)) continue
    const key = `${MANAGED_PREFIX}${name}`
    next[key] = withWorkspaceCwd(group as AgyHookGroup, workspace)
    managed.push(key)
  }

  const serialized = `${JSON.stringify(next, null, 2)}\n`
  const prevSerialized = fs.existsSync(output) ? fs.readFileSync(output, "utf8") : ""
  const synced = serialized !== prevSerialized

  if (synced) atomicWrite(output, serialized)

  // Persist managed key list (or clear it if empty).
  try {
    if (managed.length > 0) {
      atomicWrite(managedListFile, `${JSON.stringify(managed, null, 2)}\n`)
    } else if (fs.existsSync(managedListFile)) {
      fs.rmSync(managedListFile)
    }
  } catch { /* ignore */ }

  return { synced, hasSource: true, output, managed }
}
