export * as AntigravitySanitizer from "./session-sanitizer.js"

import { Message } from "@opencode/ai/effect"
import type { Context } from "@opencode/plugin/effect/plugin"
import { Effect } from "effect"
import { AntigravityProvider } from "./provider.js"

type Part = Message["content"][number]
type ToolCall = Extract<Part, { type: "tool-call" }>

const MAX_PREVIEW = 160

const truncate = (value: string): string => {
  const text = value.replace(/\s+/g, " ").trim()
  return text.length <= MAX_PREVIEW ? text : `${text.slice(0, MAX_PREVIEW - 1)}…`
}

/** The renderer persists tool arguments as JSON strings, so accept both shapes. */
const parseArguments = (input: unknown): unknown => {
  if (typeof input !== "string") return input
  try {
    return JSON.parse(input)
  } catch {
    return input
  }
}

const summarize = (input: unknown): string => {
  const value = parseArguments(input)
  if (value === undefined || value === null) return ""
  if (typeof value === "string") return truncate(value)
  if (typeof value !== "object") return truncate(String(value))
  const record = value as Record<string, unknown>
  for (const key of ["command", "filePath", "path", "query", "pattern", "url", "prompt", "description", "title"]) {
    const field = record[key]
    if (typeof field === "string" && field.trim().length > 0) return truncate(field)
  }
  try {
    return truncate(JSON.stringify(value))
  } catch {
    return ""
  }
}

const note = (call: ToolCall, failed: boolean): string => {
  const name = call.name.length > 0 ? call.name : "tool"
  const summary = summarize(call.input)
  const status = failed ? " (failed)" : ""
  return summary.length > 0 ? `[provider ran ${name}${status}: ${summary}]` : `[provider ran ${name}${status}]`
}

/**
 * Reduce a request to the shape every host protocol understands.
 *
 * Antigravity owns its tool loop, so each tool it runs is stored as a provider-executed call and
 * result. That shape is not portable: OpenAI Chat rejects an assistant tool result outright,
 * Anthropic only knows a few server tool result types, and Google accepts tool calls only. A
 * session that used Antigravity therefore cannot continue on another provider.
 *
 * The stored history is left untouched. A request that targets another provider drops both ends
 * of every provider-executed pair and leaves a short text note in their place, so the model keeps
 * the context of what already happened without a part the target cannot encode.
 */
export const sanitize = (messages: readonly Message[]): Message[] => {
  const providerExecuted = new Set<string>()
  const failed = new Set<string>()
  for (const message of messages) {
    if (message.role !== "assistant" && message.role !== "tool") continue
    for (const part of message.content) {
      if (part.type !== "tool-call" && part.type !== "tool-result") continue
      if (part.providerExecuted === true) providerExecuted.add(part.id)
      if (part.type === "tool-result" && part.result.type === "error") failed.add(part.id)
    }
  }
  if (providerExecuted.size === 0) return messages as Message[]

  const clean: Message[] = []
  for (const message of messages) {
    if (message.role !== "assistant" && message.role !== "tool") {
      clean.push(message)
      continue
    }
    const content: Part[] = []
    const notes: string[] = []
    let changed = false
    for (const part of message.content) {
      if ((part.type === "tool-call" || part.type === "tool-result") && providerExecuted.has(part.id)) {
        changed = true
        if (part.type === "tool-call") notes.push(note(part, failed.has(part.id)))
        continue
      }
      content.push(part)
    }
    if (!changed) {
      clean.push(message)
      continue
    }
    if (content.length === 0 && notes.length === 0) continue
    if (notes.length > 0) content.push({ type: "text", text: notes.join("\n") })
    // Copy instead of editing in place: the same message objects are the stored history, and a
    // request for another provider must not strip parts Antigravity still needs on its next turn.
    clean.push(
      Message.make({
        ...(message.id === undefined ? {} : { id: message.id }),
        role: message.role,
        content,
        ...(message.metadata === undefined ? {} : { metadata: message.metadata }),
        ...(message.providerMetadata === undefined ? {} : { providerMetadata: message.providerMetadata }),
        ...(message.native === undefined ? {} : { native: message.native }),
      }),
    )
  }
  return clean
}

/**
 * Project the history for every request that leaves for a provider other than Antigravity.
 *
 * `context` covers the agent turn. `compaction`, `title` and `generate` build their own requests
 * from the same history and would otherwise fail on the same parts.
 */
export const register = Effect.fn("AntigravitySanitizer.register")(function* (ctx: Context) {
  const apply = (event: { model: { providerID: string }; messages: Message[] }) => {
    if (event.model.providerID === AntigravityProvider.ID) return
    event.messages = sanitize(event.messages)
  }
  yield* ctx.session.hook("context", (event) => Effect.sync(() => apply(event)))
  yield* ctx.session.hook("compaction", (event) => Effect.sync(() => apply(event)))
  yield* ctx.session.hook("generate", (event) => Effect.sync(() => apply(event)))
  yield* ctx.session.hook("title", (event) => Effect.sync(() => apply(event)))
})
