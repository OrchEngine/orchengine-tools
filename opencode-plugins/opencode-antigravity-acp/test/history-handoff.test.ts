import assert from "node:assert/strict"
import test from "node:test"
import type { ContentBlock } from "@agentclientprotocol/sdk"
import type { LanguageModelV3CallOptions } from "@ai-sdk/provider"
import type { AntigravityACP } from "../antigravity/acp.js"
import { AntigravitySession } from "../antigravity/session.js"
import { makeRenderer, readAttachments, readHistory, readPrompt } from "../language-model/antigravity-language-model.js"

function makeOptions(prompt: LanguageModelV3CallOptions["prompt"]): LanguageModelV3CallOptions {
  return { prompt }
}

function makeMockHarness(options: { resumeFails?: boolean } = {}) {
  const sessions: Array<{ id: string; prompts: Array<string | readonly ContentBlock[]>; closed: boolean; resumed: boolean }> = []
  let nextSessionId = 1
  let currentClosedResolve: (() => void) | undefined

  const connect = async (): Promise<AntigravitySession.Connection> => {
    let closedResolve!: () => void
    const closed = new Promise<void>((resolve) => {
      closedResolve = resolve
    })
    currentClosedResolve = closedResolve

    return {
      closed,
      newSession: async () => {
        const id = `acp-${nextSessionId++}`
        sessions.push({ id, prompts: [], closed: false, resumed: false })
        return {
          sessionId: id,
          models: [{ slug: "gemini-4-hydrogen-medium", name: "Gemini 4 Hydrogen" }],
          currentModel: "gemini-4-hydrogen-medium",
        }
      },
      resume: async (sessionId) => {
        if (options.resumeFails) throw new Error("Cannot resume")
        sessions.push({ id: sessionId, prompts: [], closed: false, resumed: true })
        return {
          sessionId,
          models: [{ slug: "gemini-4-hydrogen-medium", name: "Gemini 4 Hydrogen" }],
          currentModel: "gemini-4-hydrogen-medium",
        }
      },
      setModel: async () => {},
      closeSession: async (sessionId) => {
        const entry = sessions.find((s) => s.id === sessionId)
        if (entry) entry.closed = true
      },
      prompt: async (sessionId, prompt, onUpdate): Promise<AntigravityACP.Turn> => {
        const entry = [...sessions].reverse().find((s) => s.id === sessionId)
        if (!entry) throw new Error(`Unknown session ${sessionId}`)
        entry.prompts.push(prompt)
        onUpdate({ kind: "message", text: "ok" })
        return { stopReason: "end_turn", usage: undefined }
      },
      close: async () => {
        closedResolve()
      },
    }
  }

  const triggerExit = () => {
    currentClosedResolve?.()
  }

  return { sessions, connect, triggerExit }
}

test("readHistory extracts prior user and assistant text while skipping system, reasoning, tool payloads, and latest user prompt", () => {
  const options = makeOptions([
    { role: "system", content: "System prompt" },
    { role: "user", content: [{ type: "text", text: "First question" }] },
    {
      role: "assistant",
      content: [
        { type: "reasoning", text: "Internal chain of thought" },
        { type: "text", text: "Let me check that." },
        { type: "tool-call", toolCallId: "tc-1", toolName: "read_file", input: { path: "README.md" } },
      ],
    },
    {
      role: "tool",
      content: [
        {
          type: "tool-result",
          toolCallId: "tc-1",
          toolName: "read_file",
          output: { type: "text", value: "hello world" },
        },
      ],
    },
    { role: "assistant", content: [{ type: "text", text: "The file says hello world." }] },
    { role: "user", content: [{ type: "text", text: "Follow-up question" }] },
  ])

  assert.equal(readPrompt(options), "Follow-up question")
  const history = readHistory(options)
  assert.deepEqual(history, [
    { role: "user", text: "First question" },
    { role: "assistant", text: "Let me check that." },
    { role: "assistant", text: "The file says hello world." },
  ])
})

test("normal Antigravity-only turns do not inject conversation history and send instructions once", async () => {
  const harness = makeMockHarness()
  const session = AntigravitySession.make({ directory: "/tmp", connect: harness.connect })

  await session.run(
    {
      sessionID: "oc-1",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [],
      prompt: "Turn 1",
    },
    () => {},
    new AbortController().signal,
  )

  await session.run(
    {
      sessionID: "oc-1",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [
        { role: "user", text: "Turn 1" },
        { role: "assistant", text: "Answer 1" },
      ],
      prompt: "Turn 2",
    },
    () => {},
    new AbortController().signal,
  )

  assert.equal(harness.sessions.length, 1)
  assert.equal(harness.sessions[0].prompts[0], "<host-instructions>\nRule 1\n</host-instructions>\n\nTurn 1")
  assert.equal(harness.sessions[0].prompts[1], "Turn 2")
})

test("switching from OpenCode to Antigravity seeds prior OpenCode history alongside instructions", async () => {
  const harness = makeMockHarness()
  const session = AntigravitySession.make({ directory: "/tmp", connect: harness.connect })

  await session.run(
    {
      sessionID: "oc-2",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [
        { role: "user", text: "OpenCode Q1" },
        { role: "assistant", text: "OpenCode A1" },
      ],
      prompt: "Now Antigravity Q2",
    },
    () => {},
    new AbortController().signal,
  )

  assert.equal(harness.sessions.length, 1)
  assert.equal(
    harness.sessions[0].prompts[0],
    "<host-instructions>\nRule 1\n</host-instructions>\n\n<conversation-history>\nUser: OpenCode Q1\nAssistant: OpenCode A1\n</conversation-history>\n\nNow Antigravity Q2",
  )
})

test("round-trip Antigravity -> OpenCode -> Antigravity injects only intervening non-Antigravity turns", async () => {
  const harness = makeMockHarness()
  const session = AntigravitySession.make({ directory: "/tmp", connect: harness.connect })

  await session.run(
    {
      sessionID: "oc-3",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [],
      prompt: "Agy Q1",
    },
    () => {},
    new AbortController().signal,
  )

  await session.run(
    {
      sessionID: "oc-3",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [
        { role: "user", text: "Agy Q1" },
        { role: "assistant", text: "Agy A1" },
        { role: "user", text: "OpenCode Q2" },
        { role: "assistant", text: "OpenCode A2" },
      ],
      prompt: "Agy Q3",
    },
    () => {},
    new AbortController().signal,
  )

  assert.equal(harness.sessions.length, 1)
  assert.equal(
    harness.sessions[0].prompts[1],
    "<conversation-history>\nUser: OpenCode Q2\nAssistant: OpenCode A2\n</conversation-history>\n\nAgy Q3",
  )
})

test("CLI exit mid-session opens a fresh ACP session and seeds full prior history", async () => {
  const harness = makeMockHarness()
  const session = AntigravitySession.make({ directory: "/tmp", connect: harness.connect })

  await session.run(
    {
      sessionID: "oc-4",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [],
      prompt: "Q1",
    },
    () => {},
    new AbortController().signal,
  )

  harness.triggerExit()
  await new Promise((resolve) => setTimeout(resolve, 0))

  await session.run(
    {
      sessionID: "oc-4",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [
        { role: "user", text: "Q1" },
        { role: "assistant", text: "A1" },
      ],
      prompt: "Q2",
    },
    () => {},
    new AbortController().signal,
  )

  assert.equal(harness.sessions.length, 2)
  assert.equal(
    harness.sessions[1].prompts[0],
    "<host-instructions>\nRule 1\n</host-instructions>\n\n<conversation-history>\nUser: Q1\nAssistant: A1\n</conversation-history>\n\nQ2",
  )
})

test("compaction/rewind anchor mismatch closes old ACP session and opens a fresh one seeded with compacted history", async () => {
  const harness = makeMockHarness()
  const session = AntigravitySession.make({ directory: "/tmp", connect: harness.connect })

  await session.run(
    {
      sessionID: "oc-5",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [
        { role: "user", text: "Old Q1" },
        { role: "assistant", text: "Old A1" },
      ],
      prompt: "Q2",
    },
    () => {},
    new AbortController().signal,
  )

  await session.run(
    {
      sessionID: "oc-5",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [
        { role: "user", text: "Summary of compacted session" },
        { role: "assistant", text: "Understood." },
      ],
      prompt: "Q3",
    },
    () => {},
    new AbortController().signal,
  )

  assert.equal(harness.sessions.length, 2)
  assert.equal(harness.sessions[0].closed, true)
  assert.equal(harness.sessions[1].closed, false)
  assert.equal(
    harness.sessions[1].prompts[0],
    "<host-instructions>\nRule 1\n</host-instructions>\n\n<conversation-history>\nUser: Summary of compacted session\nAssistant: Understood.\n</conversation-history>\n\nQ3",
  )
})

test("native ACP session resume restores session without duplicating history, and falls back when resume fails", async () => {
  const store = new Map<string, AntigravitySession.PersistedSession>()
  store.set("oc-6", { acpSessionId: "acp-persisted", lastUserIndex: 0, lastUserText: "Q1" })

  const resumeHarness = makeMockHarness()
  const resumed = AntigravitySession.make({
    directory: "/tmp",
    connect: resumeHarness.connect,
    loadSession: async (id) => store.get(id),
    saveSession: async (id, state) => {
      if (state) store.set(id, state)
      else store.delete(id)
    },
  })

  await resumed.run(
    {
      sessionID: "oc-6",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [
        { role: "user", text: "Q1" },
        { role: "assistant", text: "A1" },
      ],
      prompt: "Q2",
    },
    () => {},
    new AbortController().signal,
  )

  assert.equal(resumeHarness.sessions.length, 1)
  assert.equal(resumeHarness.sessions[0].id, "acp-persisted")
  assert.equal(resumeHarness.sessions[0].resumed, true)
  assert.equal(resumeHarness.sessions[0].prompts[0], "Q2")

  const fallbackHarness = makeMockHarness({ resumeFails: true })
  const fallback = AntigravitySession.make({
    directory: "/tmp",
    connect: fallbackHarness.connect,
    loadSession: async (id) => store.get(id),
  })

  await fallback.run(
    {
      sessionID: "oc-6",
      kind: "primary",
      model: "gemini-4-hydrogen",
      instructions: "Rule 1",
      history: [
        { role: "user", text: "Q1" },
        { role: "assistant", text: "A1" },
      ],
      prompt: "Q2",
    },
    () => {},
    new AbortController().signal,
  )

  assert.equal(fallbackHarness.sessions.length, 1)
  assert.equal(fallbackHarness.sessions[0].resumed, false)
  assert.equal(
    fallbackHarness.sessions[0].prompts[0],
    "<host-instructions>\nRule 1\n</host-instructions>\n\n<conversation-history>\nUser: Q1\nAssistant: A1\n</conversation-history>\n\nQ2",
  )
})

test("agent mode hints notify ACP when entering and leaving plan mode", async () => {
  const harness = makeMockHarness()
  const session = AntigravitySession.make({ directory: "/tmp", connect: harness.connect })

  await session.run(
    {
      sessionID: "oc-7",
      kind: "primary",
      agent: "plan",
      model: "gemini-4-hydrogen",
      prompt: "Investigate",
    },
    () => {},
    new AbortController().signal,
  )

  await session.run(
    {
      sessionID: "oc-7",
      kind: "primary",
      agent: "plan",
      model: "gemini-4-hydrogen",
      history: [
        { role: "user", text: "Investigate" },
        { role: "assistant", text: "Plan ready" },
      ],
      prompt: "Refine plan",
    },
    () => {},
    new AbortController().signal,
  )

  await session.run(
    {
      sessionID: "oc-7",
      kind: "primary",
      agent: "build",
      model: "gemini-4-hydrogen",
      history: [
        { role: "user", text: "Investigate" },
        { role: "assistant", text: "Plan ready" },
        { role: "user", text: "Refine plan" },
        { role: "assistant", text: "Refined" },
      ],
      prompt: "Implement",
    },
    () => {},
    new AbortController().signal,
  )

  assert.match(String(harness.sessions[0].prompts[0]), /<host-agent>[\s\S]*read-only planning mode[\s\S]*<\/host-agent>/)
  assert.equal(harness.sessions[0].prompts[1], "Refine plan")
  assert.match(String(harness.sessions[0].prompts[2]), /<host-agent>[\s\S]*execution mode enabled[\s\S]*<\/host-agent>/)
})

test("readAttachments maps file parts to ACP ContentBlocks and session.run forwards them", async () => {
  const options = makeOptions([
    {
      role: "user",
      content: [
        { type: "file", filename: "shot.png", mediaType: "image/png", data: new Uint8Array([1, 2, 3]) },
        { type: "file", filename: "clip.mp3", mediaType: "audio/mpeg", data: "data:audio/mpeg;base64,QUJD" },
        { type: "file", filename: "spec.md", mediaType: "text/markdown", data: new URL("file:///tmp/spec.md") },
      ],
    },
  ])

  assert.equal(readPrompt(options), "[attachment]")
  const attachments = readAttachments(options)
  assert.deepEqual(attachments, [
    { type: "image", mimeType: "image/png", data: "AQID" },
    { type: "audio", mimeType: "audio/mpeg", data: "QUJD" },
    { type: "resource_link", uri: "file:///tmp/spec.md", name: "spec.md", mimeType: "text/markdown" },
  ])

  const harness = makeMockHarness()
  const session = AntigravitySession.make({ directory: "/tmp", connect: harness.connect })
  await session.run(
    {
      sessionID: "oc-8",
      kind: "primary",
      model: "gemini-4-hydrogen",
      prompt: "[attachment]",
      attachments,
    },
    () => {},
    new AbortController().signal,
  )

  assert.deepEqual(harness.sessions[0].prompts[0], [{ type: "text", text: "[attachment]" }, ...attachments])
})

test("makeRenderer preserves captured tool output and bounds oversized tool-call input as valid JSON", () => {
  const renderer = makeRenderer()
  assert.deepEqual(
    renderer.push({
      kind: "tool-call",
      call: {
        toolCallId: "t-1",
        toolName: "write_file",
        args: { path: "a.ts", content: "x".repeat(5_000) },
        status: "in_progress",
        title: "Write a.ts",
      },
    }),
    [],
  )
  const settled = renderer.push({
    kind: "tool-call-update",
    call: { toolCallId: "t-1", status: "completed", output: "export const x = 1" },
  })
  assert.equal(settled.length, 2)
  assert.equal(settled[0].type, "tool-call")
  if (settled[0].type === "tool-call") {
    assert.equal(settled[0].toolName, "write")
    assert.ok(settled[0].input.length <= 400)
    const parsed = JSON.parse(settled[0].input) as { filePath: string; content: string }
    assert.equal(parsed.filePath, "a.ts")
    assert.ok(parsed.content.endsWith("..."))
  }
  assert.equal(settled[1].type, "tool-result")
  if (settled[1].type === "tool-result") {
    assert.equal(settled[1].toolName, "write")
    assert.equal(settled[1].result, "export const x = 1")
  }
})

test("makeRenderer brackets text and reasoning segments with start/end and maps read_file/edit_file", () => {
  const renderer = makeRenderer()
  assert.deepEqual(renderer.push({ kind: "thought", text: "Thinking..." }), [
    { type: "reasoning-start", id: "reasoning-0" },
    { type: "reasoning-delta", id: "reasoning-0", delta: "Thinking..." },
  ])
  assert.deepEqual(renderer.push({ kind: "message", text: "Checking file" }), [
    { type: "reasoning-end", id: "reasoning-0" },
    { type: "text-start", id: "text-0" },
    { type: "text-delta", id: "text-0", delta: "Checking file" },
  ])
  const readSettled = renderer.push({
    kind: "tool-call",
    call: {
      toolCallId: "t-read",
      toolName: "read_file",
      args: { Path: "/tmp/a.zig", StartLine: 10, EndLine: 20 },
      status: "completed",
      output: "10: const x = 1;",
    },
  })
  assert.deepEqual(readSettled, [
    { type: "text-end", id: "text-0" },
    {
      type: "tool-call",
      toolCallId: "t-read",
      toolName: "read",
      input: JSON.stringify({ filePath: "/tmp/a.zig", offset: 10, limit: 11 }),
      providerExecuted: true,
    },
    {
      type: "tool-result",
      toolCallId: "t-read",
      toolName: "read",
      result: "10: const x = 1;",
      isError: false,
    },
  ])
  assert.deepEqual(renderer.push({ kind: "message", text: "Done." }), [
    { type: "text-start", id: "text-1" },
    { type: "text-delta", id: "text-1", delta: "Done." },
  ])
  assert.deepEqual(renderer.end(), [{ type: "text-end", id: "text-1" }])
})

test("large compacted checkpoint context is forwarded intact without truncation", async () => {
  const harness = makeMockHarness()
  const session = AntigravitySession.make({ directory: "/tmp", connect: harness.connect })
  const checkpoint = `<conversation-checkpoint>\n<summary>\n## Objective\n- Fix #319\n</summary>\n<recent-context>\n${"x".repeat(40_000)}\n</recent-context>\n</conversation-checkpoint>`

  await session.run(
    {
      sessionID: "oc-9",
      kind: "primary",
      model: "gemini-4-hydrogen",
      history: [{ role: "user", text: checkpoint }],
      prompt: "Continue #319",
    },
    () => {},
    new AbortController().signal,
  )

  const sent = String(harness.sessions[0].prompts[0])
  assert.ok(sent.includes("## Objective\n- Fix #319"))
  assert.ok(sent.includes("</recent-context>"))
  assert.ok(!sent.includes("[... truncated ...]"))
})
