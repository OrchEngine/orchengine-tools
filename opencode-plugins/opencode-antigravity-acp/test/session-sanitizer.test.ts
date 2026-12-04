import assert from "node:assert/strict"
import test from "node:test"
import { Message } from "@opencode/ai/effect"
import { sanitize } from "../session-sanitizer.js"

const call = (id: string, name = "bash", input: unknown = '{"command":"git status"}') => ({
  type: "tool-call" as const,
  id,
  name,
  input,
  providerExecuted: true,
})

const result = (id: string, name = "bash", value = "ok", type: "text" | "error" = "text") => ({
  type: "tool-result" as const,
  id,
  name,
  result: { type, value },
  providerExecuted: true,
})

test("replaces provider-executed calls with a text note", () => {
  const message = Message.assistant([
    { type: "text", text: "Checking." },
    call("t1"),
    result("t1"),
  ])

  const [clean] = sanitize([message])

  assert.deepEqual(
    clean.content.map((part) => part.type),
    ["text", "text"],
  )
  assert.equal((clean.content[0] as { text: string }).text, "Checking.")
  assert.equal((clean.content[1] as { text: string }).text, "[provider ran bash: git status]")
})

test("keeps host-executed tool calls and results", () => {
  const message = Message.make({
    role: "assistant",
    content: [{ type: "tool-call", id: "host", name: "read", input: { filePath: "a.ts" } }],
  })
  const tool = Message.make({
    role: "tool",
    content: [{ type: "tool-result", id: "host", name: "read", result: { type: "text", value: "ok" } }],
  })

  const clean = sanitize([message, tool])

  assert.equal(clean.length, 2)
  assert.deepEqual(clean[0].content, message.content)
  assert.deepEqual(clean[1].content, tool.content)
})

test("does not edit the stored message", () => {
  const message = Message.assistant([call("t1"), result("t1")])

  const [clean] = sanitize([message])

  assert.equal(clean.content.length, 1)
  assert.deepEqual(
    message.content.map((part) => part.type),
    ["tool-call", "tool-result"],
  )
})

test("drops a tool message that only carried server results", () => {
  const tool = Message.make({ role: "tool", content: [result("t1")] })

  assert.deepEqual(sanitize([tool]), [])
})

test("marks a failed server call", () => {
  const message = Message.make({
    role: "assistant",
    content: [call("t1", "ask_question", '{"questions":"[array(1)]"}'), result("t1", "ask_question", "Run ask_question", "error")],
  })

  const [clean] = sanitize([message])

  assert.equal((clean.content[0] as { text: string }).text, "[provider ran ask_question (failed): {\"questions\":\"[array(1)]\"}]")
})

test("leaves a request without provider-executed parts alone", () => {
  const messages = [Message.user("hi"), Message.assistant("hello")]

  assert.deepEqual(sanitize(messages), messages)
})
