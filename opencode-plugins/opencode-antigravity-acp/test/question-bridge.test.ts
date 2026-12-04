import assert from "node:assert/strict"
import test from "node:test"
import type { CreateElicitationRequest } from "@agentclientprotocol/sdk"
import { fromElicitation } from "../question-bridge.js"

const form = (properties: Record<string, unknown>, mode = "form"): CreateElicitationRequest =>
  ({
    mode,
    message: "The agent has a question.",
    sessionId: "session",
    requestedSchema: { type: "object", properties },
  }) as unknown as CreateElicitationRequest

const choices = (...pairs: ReadonlyArray<readonly [string, string]>) => ({
  type: "string",
  oneOf: pairs.map(([value, title]) => ({ const: value, title })),
})

test("maps a single choice and typed answer", () => {
  const bridge = fromElicitation(
    form({
      q1: { ...choices(["1", "bun"], ["2", "npm"]), title: "Which package manager?" },
      q1_other: { type: "string", title: "Other" },
    }),
  )

  assert.ok(bridge)
  assert.equal(bridge.questions.length, 1)
  assert.equal(bridge.questions[0]?.question, "Which package manager?")
  assert.deepEqual(
    bridge.questions[0]?.options.map((option) => option.label),
    ["bun", "npm"],
  )

  assert.deepEqual(bridge.respond([["bun"]]), { q1: "1" })
  assert.deepEqual(bridge.respond([["npm"]]), { q1: "2" })
  assert.deepEqual(bridge.respond([["pnpm"]]), { q1_other: "pnpm" })
  assert.equal(bridge.respond([[]]), undefined)
})

test("maps a multiple choice", () => {
  const bridge = fromElicitation(
    form({
      q2: {
        type: "array",
        title: "Pick runtimes",
        items: choices(["a", "Bun"], ["b", "Node"]),
      },
    }),
  )

  assert.ok(bridge)
  assert.equal(bridge.questions[0]?.multiple, true)
  assert.deepEqual(bridge.respond([["Bun", "Node"]]), { q2: ["a", "b"] })
})

test("maps a free-form only question", () => {
  const bridge = fromElicitation(
    form({
      q1_other: { type: "string", title: "Anything else?" },
    }),
  )

  assert.ok(bridge)
  assert.equal(bridge.questions[0]?.question, "Anything else?")
  assert.deepEqual(bridge.questions[0]?.options, [])
  assert.deepEqual(bridge.respond([["yes"]]), { q1_other: "yes" })
})

test("restores numeric order and keeps the original keys", () => {
  const bridge = fromElicitation(
    form({
      q2: { ...choices(["2", "second"]), title: "Second" },
      q1: { ...choices(["1", "first"]), title: "First" },
    }),
  )

  assert.ok(bridge)
  assert.deepEqual(
    bridge.questions.map((question) => question.question),
    ["First", "Second"],
  )
  assert.deepEqual(bridge.respond([["first"], ["second"]]), { q1: "1", q2: "2" })
})

test("makes duplicate labels unique and resolves the suffixed label", () => {
  const bridge = fromElicitation(
    form({
      q1: choices(["a", "same"], ["b", "same"]),
    }),
  )

  assert.ok(bridge)
  assert.deepEqual(
    bridge.questions[0]?.options.map((option) => option.label),
    ["same", "same (2)"],
  )
  assert.deepEqual(bridge.respond([["same (2)"]]), { q1: "b" })
})

test("declines forms that are not questions", () => {
  assert.equal(fromElicitation(form({ unrelated: { type: "string" } })), undefined)
  assert.equal(fromElicitation(form({ q1: choices(["1", "one"]) }, "url")), undefined)
})
