import { afterEach, beforeEach, describe, expect, test } from "bun:test"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import {
  AGY_HOOKS_OUTPUT,
  AGY_HOOKS_SOURCE,
  MANAGED_LIST,
  MANAGED_PREFIX,
  syncAgyHooks,
} from "../agy-hook-sync.js"

let workspace: string

beforeEach(() => {
  workspace = fs.mkdtempSync(path.join(os.tmpdir(), "agy-hook-sync-"))
})

afterEach(() => {
  fs.rmSync(workspace, { recursive: true, force: true })
})

function writeSource(contents: unknown): void {
  const file = path.join(workspace, AGY_HOOKS_SOURCE)
  fs.mkdirSync(path.dirname(file), { recursive: true })
  fs.writeFileSync(file, JSON.stringify(contents, null, 2))
}

function readOutput(): Record<string, unknown> {
  return JSON.parse(fs.readFileSync(path.join(workspace, AGY_HOOKS_OUTPUT), "utf8"))
}

describe("syncAgyHooks", () => {
  test("no-op when source file is absent", () => {
    const result = syncAgyHooks(workspace)
    expect(result.hasSource).toBe(false)
    expect(result.synced).toBe(false)
    expect(fs.existsSync(path.join(workspace, AGY_HOOKS_OUTPUT))).toBe(false)
  })

  test("injects pre-PR-creation PreToolUse hook under managed namespace", () => {
    // agy PreToolUse matcher targets the tool name (e.g. run_command); the
    // hook script inspects toolCall.args.CommandLine for `gh pr create`.
    writeSource({
      "pre-pr-create": {
        enabled: true,
        PreToolUse: [
          {
            matcher: "run_command",
            hooks: [{ type: "command", command: "/hooks/pre-pr-create.sh", timeout: 10 }],
          },
        ],
      },
    })

    const result = syncAgyHooks(workspace)
    expect(result.hasSource).toBe(true)
    expect(result.synced).toBe(true)
    expect(result.managed).toEqual([`${MANAGED_PREFIX}pre-pr-create`])

    const out = readOutput()
    expect(out[`${MANAGED_PREFIX}pre-pr-create`]).toEqual({
      enabled: true,
      PreToolUse: [
        {
          matcher: "run_command",
          hooks: [{ type: "command", command: "/hooks/pre-pr-create.sh", timeout: 10 }],
        },
      ],
    })
  })

  test("preserves existing non-managed agy hooks", () => {
    const output = path.join(workspace, AGY_HOOKS_OUTPUT)
    fs.mkdirSync(path.dirname(output), { recursive: true })
    fs.writeFileSync(
      output,
      JSON.stringify({ mine: { SessionStart: [{ type: "command", command: "echo hi" }] } }, null, 2),
    )

    writeSource({ synced: { Stop: [{ type: "command", command: "echo bye" }] } })
    syncAgyHooks(workspace)

    const out = readOutput()
    expect(out["mine"]).toEqual({ SessionStart: [{ type: "command", command: "echo hi" }] })
    expect(out[`${MANAGED_PREFIX}synced`]).toEqual({ Stop: [{ type: "command", command: "echo bye" }] })
  })

  test("removes previously-managed keys no longer in source", () => {
    writeSource({ a: { Stop: [{ type: "command", command: "echo a" }] }, b: { Stop: [{ type: "command", command: "echo b" }] } })
    syncAgyHooks(workspace)
    expect(Object.keys(readOutput())).toEqual([`${MANAGED_PREFIX}a`, `${MANAGED_PREFIX}b`])

    writeSource({ a: { Stop: [{ type: "command", command: "echo a" }] } })
    syncAgyHooks(workspace)
    const out = readOutput()
    expect(Object.keys(out)).toEqual([`${MANAGED_PREFIX}a`])
  })

  test("cleans up managed keys when source file is removed", () => {
    writeSource({ a: { Stop: [{ type: "command", command: "echo a" }] } })
    syncAgyHooks(workspace)
    expect(readOutput()[`${MANAGED_PREFIX}a`]).toBeDefined()

    fs.rmSync(path.join(workspace, AGY_HOOKS_SOURCE))
    const result = syncAgyHooks(workspace)
    expect(result.hasSource).toBe(false)
    expect(readOutput()[`${MANAGED_PREFIX}a`]).toBeUndefined()
    expect(fs.existsSync(path.join(workspace, MANAGED_LIST))).toBe(false)
  })

  test("is idempotent: second sync reports no change", () => {
    writeSource({ a: { Stop: [{ type: "command", command: "echo a" }] } })
    expect(syncAgyHooks(workspace).synced).toBe(true)
    expect(syncAgyHooks(workspace).synced).toBe(false)
  })

  test("does not clobber unrelated keys added to output", () => {
    writeSource({ a: { Stop: [{ type: "command", command: "echo a" }] } })
    syncAgyHooks(workspace)
    const out = readOutput()
    out["user-added"] = { SessionStart: [{ type: "command", command: "echo user" }] }
    fs.writeFileSync(path.join(workspace, AGY_HOOKS_OUTPUT), JSON.stringify(out, null, 2))

    syncAgyHooks(workspace)
    const after = readOutput()
    expect(after["user-added"]).toEqual({ SessionStart: [{ type: "command", command: "echo user" }] })
    expect(after[`${MANAGED_PREFIX}a`]).toBeDefined()
  })

  test("rebases workspace-relative .opencode paths for the .agents working directory", () => {
    writeSource({
      guard: {
        PreToolUse: [
          {
            matcher: "run_command",
            hooks: [{ type: "command", command: "node .opencode/hooks/open-pr-guardrail.mjs", timeout: 10 }],
          },
        ],
        Stop: [
          { type: "command", command: "./.opencode/hooks/stop.sh --config=./.opencode/stop.json" },
          { type: "command", command: "sh -c 'node .opencode/hooks/quoted.mjs'" },
        ],
      },
    })

    syncAgyHooks(workspace)

    const group = readOutput()[`${MANAGED_PREFIX}guard`] as {
      PreToolUse: { hooks: { command: string; timeout?: number }[] }[]
      Stop: { command: string }[]
    }
    expect(group.PreToolUse[0].hooks[0]).toEqual({
      type: "command",
      command: "node ../.opencode/hooks/open-pr-guardrail.mjs",
      timeout: 10,
    })
    expect(group.Stop[0].command).toBe("../.opencode/hooks/stop.sh --config=../.opencode/stop.json")
    expect(group.Stop[1].command).toBe("sh -c 'node ../.opencode/hooks/quoted.mjs'")
  })

  test("leaves absolute and already-rebased paths alone", () => {
    writeSource({
      paths: {
        Stop: [
          { type: "command", command: "node /opt/hooks/open-pr-guardrail.mjs" },
          { type: "command", command: "node ../.opencode/hooks/open-pr-guardrail.mjs" },
          { type: "command", command: "node ~/.opencode/hooks/open-pr-guardrail.mjs" },
          { type: "command", command: "echo done" },
        ],
      },
    })

    syncAgyHooks(workspace)

    const group = readOutput()[`${MANAGED_PREFIX}paths`] as { Stop: { command: string }[] }
    expect(group.Stop.map((hook) => hook.command)).toEqual([
      "node /opt/hooks/open-pr-guardrail.mjs",
      "node ../.opencode/hooks/open-pr-guardrail.mjs",
      "node ~/.opencode/hooks/open-pr-guardrail.mjs",
      "echo done",
    ])
  })

  test("rebases once and stays idempotent", () => {
    writeSource({ guard: { Stop: [{ type: "command", command: "node .opencode/hooks/a.mjs" }] } })
    expect(syncAgyHooks(workspace).synced).toBe(true)
    expect(syncAgyHooks(workspace).synced).toBe(false)

    const group = readOutput()[`${MANAGED_PREFIX}guard`] as { Stop: { command: string }[] }
    expect(group.Stop[0].command).toBe("node ../.opencode/hooks/a.mjs")
  })

  test("repairs a pre-existing unmanaged entry that uses a workspace-relative path", () => {
    // An older setup (or a manual copy) left the source group under its plain name, next to the
    // managed copy. Its relative path is broken from `.agents/`, so the sync must repair it too.
    const output = path.join(workspace, AGY_HOOKS_OUTPUT)
    fs.mkdirSync(path.dirname(output), { recursive: true })
    fs.writeFileSync(
      output,
      JSON.stringify(
        {
          "open-pr-guardrail": {
            PreToolUse: [
              {
                matcher: "run_command|bash",
                hooks: [{ type: "command", command: "node .opencode/hooks/open-pr-guardrail.mjs" }],
              },
            ],
          },
        },
        null,
        2,
      ),
    )

    writeSource({ "open-pr-guardrail": { PreToolUse: [{ matcher: "bash", hooks: [{ type: "command", command: "node .opencode/hooks/open-pr-guardrail.mjs" }] }] } })
    syncAgyHooks(workspace)

    const out = readOutput()
    expect((out["open-pr-guardrail"] as any).PreToolUse[0].hooks[0].command).toBe(
      "node ../.opencode/hooks/open-pr-guardrail.mjs",
    )
    expect((out[`${MANAGED_PREFIX}open-pr-guardrail`] as any).PreToolUse[0].hooks[0].command).toBe(
      "node ../.opencode/hooks/open-pr-guardrail.mjs",
    )
  })

  test("repairs existing entries even when the source file is absent", () => {
    const output = path.join(workspace, AGY_HOOKS_OUTPUT)
    fs.mkdirSync(path.dirname(output), { recursive: true })
    fs.writeFileSync(
      output,
      JSON.stringify(
        {
          leftover: {
            PreToolUse: [{ matcher: "bash", hooks: [{ type: "command", command: "node .opencode/hooks/x.mjs" }] }],
          },
        },
        null,
        2,
      ),
    )

    const result = syncAgyHooks(workspace)
    expect(result.hasSource).toBe(false)
    expect(result.synced).toBe(true)
    expect((readOutput().leftover as any).PreToolUse[0].hooks[0].command).toBe("node ../.opencode/hooks/x.mjs")
  })

  test("ignores malformed source json", () => {
    const file = path.join(workspace, AGY_HOOKS_SOURCE)
    fs.mkdirSync(path.dirname(file), { recursive: true })
    fs.writeFileSync(file, "{ not json")
    const result = syncAgyHooks(workspace)
    expect(result.hasSource).toBe(true)
    expect(readOutput()).toEqual({})
  })
})
