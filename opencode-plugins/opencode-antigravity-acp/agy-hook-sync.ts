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
//
// agy runs hook commands with `.agents/` as the working directory, while the
// source is authored from the workspace root. Workspace-relative `.opencode/`
// paths are therefore rebased to `../.opencode/` when they are written out.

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

/**
 * agy runs a hook command with `.agents/` as its working directory. The source is written from
 * the workspace root, so a relative `.opencode/...` path would resolve to `.agents/.opencode/...`
 * and never find the file. Rebase those references one level up.
 *
 * Absolute paths, `~/` paths, and references already starting with `../` are left alone.
 */
export function rebaseHookCommand(command: string): string {
  // The leading character is kept so the reference can follow a space, a quote, `=`, or a shell
  // operator. A `/` or `.` before `.opencode` means the path is already absolute or rebased.
  return command.replace(/(^|[\s"'=(\`;&|])(?:\.\/)?\.opencode\//g, "$1../.opencode/")
}

const SHELL_HOOK_KEYS = ["SessionStart", "PreInvocation", "PostInvocation", "Stop"] as const
const TOOL_HOOK_KEYS = ["PreToolUse", "PostToolUse"] as const

const rebaseShellHook = (hook: AgyShellHook): AgyShellHook =>
  typeof hook.command === "string" ? { ...hook, command: rebaseHookCommand(hook.command) } : hook

/** Copy a group, rebasing every command the group can run. */
function rebaseGroup(group: AgyHookGroup): AgyHookGroup {
  const next: AgyHookGroup = { ...group }
  for (const key of SHELL_HOOK_KEYS) {
    const hooks = group[key]
    if (Array.isArray(hooks)) next[key] = hooks.map(rebaseShellHook)
  }
  for (const key of TOOL_HOOK_KEYS) {
    const matches = group[key]
    if (!Array.isArray(matches)) continue
    next[key] = matches.map((match) => ({
      ...match,
      hooks: Array.isArray(match.hooks) ? match.hooks.map(rebaseShellHook) : match.hooks,
    }))
  }
  return next
}

/** Rebase every group in a file and report whether any command changed. */
function rebaseFile(hooks: AgyHooksFile): boolean {
  let changed = false
  for (const key of Object.keys(hooks)) {
    const group = hooks[key]
    if (!isPlainObject(group)) continue
    const rebased = rebaseGroup(group as AgyHookGroup)
    if (JSON.stringify(rebased) !== JSON.stringify(group)) changed = true
    hooks[key] = rebased
  }
  return changed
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
    // Clean up any previously injected keys, repair old relative paths, then stop.
    const prevManaged = readManagedList(managedListFile)
    if (fs.existsSync(output)) {
      const existing = readOutputHooks(output)
      for (const key of prevManaged) delete existing[key]
      const repaired = rebaseFile(existing)
      const removed = prevManaged.length > 0
      if (repaired || removed) atomicWrite(output, `${JSON.stringify(existing, null, 2)}\n`)
      if (removed) {
        try { fs.rmSync(managedListFile) } catch { /* ignore */ }
      }
      if (repaired || removed) return { synced: true, hasSource: false, output, managed: [] }
    } else if (prevManaged.length > 0) {
      try { fs.rmSync(managedListFile) } catch { /* ignore */ }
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
    next[key] = rebaseGroup(group as AgyHookGroup)
    managed.push(key)
  }

  // Repair every entry, including user-authored ones. Everything in this file runs from
  // `.agents/`, so a workspace-relative `.opencode/...` path is broken regardless of its key.
  // Older setups and manual copies leave such entries behind next to the managed one.
  rebaseFile(next)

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
