export * as AntigravityLanguageModel from "./antigravity-language-model.js"

import type {
  LanguageModelV3,
  LanguageModelV3CallOptions,
  LanguageModelV3FinishReason,
  LanguageModelV3Message,
  LanguageModelV3StreamPart,
  LanguageModelV3StreamResult,
} from "@ai-sdk/provider"
import type { ContentBlock } from "@agentclientprotocol/sdk"
import type { AntigravityACP } from "../antigravity/acp.js"
import type { AntigravitySession } from "../antigravity/session.js"

const PROVIDER_ID = "antigravity"

/** OpenCode names the session of every request in this header. */
export const SESSION_HEADER = "x-opencode-session-id"
/** Set by the session hook. */
export const KIND_HEADER = "x-opencode-antigravity-kind"
export const AGENT_HEADER = "x-opencode-antigravity-agent"

export interface Dependencies {
  readonly run: (
    request: AntigravitySession.Request,
    onUpdate: (update: AntigravityACP.Update) => void,
    signal: AbortSignal,
  ) => Promise<AntigravityACP.Turn>
}

export class Model implements LanguageModelV3 {
  readonly specificationVersion = "v3"
  readonly provider = PROVIDER_ID
  readonly supportedUrls = {}

  constructor(
    readonly modelId: string,
    readonly dependencies: Dependencies,
  ) {}

  async doGenerate(_options: LanguageModelV3CallOptions): Promise<never> {
    throw new Error("Antigravity models only support streaming")
  }

  async doStream(options: LanguageModelV3CallOptions): Promise<LanguageModelV3StreamResult> {
    const abort = new AbortController()
    const signal = options.abortSignal ? AbortSignal.any([abort.signal, options.abortSignal]) : abort.signal
    const headers = options.headers ?? {}
    const settings = options.providerOptions?.[PROVIDER_ID]
    const request: AntigravitySession.Request = {
      sessionID: headers[SESSION_HEADER],
      agent: headers[AGENT_HEADER],
      kind: headers[KIND_HEADER],
      model: this.modelId,
      slug: typeof settings?.slug === "string" ? settings.slug : undefined,
      effort: typeof settings?.effort === "string" ? settings.effort : undefined,
      prompt: readPrompt(options),
      instructions: readInstructions(options),
      history: readHistory(options),
      attachments: readAttachments(options),
    }
    const renderer = makeRenderer()
    let cancelled = false
    let task: Promise<void>
    const stream = new ReadableStream<LanguageModelV3StreamPart>({
      start: (controller) => {
        controller.enqueue({ type: "stream-start", warnings: [] })
        const flush = () => {
          for (const part of renderer.end()) controller.enqueue(part)
        }
        task = this.dependencies
          .run(
            request,
            (update) => {
              if (cancelled) return
              for (const part of renderer.push(update)) controller.enqueue(part)
            },
            signal,
          )
          .then(
            (turn) => {
              if (cancelled) return
              flush()
              controller.enqueue({
                type: "finish",
                usage: usage(turn.usage),
                finishReason: finishReason(turn.stopReason),
              })
              controller.close()
            },
            (error) => {
              if (cancelled) return
              flush()
              controller.error(error)
            },
          )
      },
      cancel: () => {
        cancelled = true
        abort.abort()
        return task
      },
    })
    return { stream }
  }
}

/**
 * The host's full system prompt is not forwarded because it describes OpenCode's own tools,
 * which the agent does not have. Instead, host `Instructions from:` blocks (e.g. global and
 * workspace AGENTS.md files) are extracted and sent separately once per CLI conversation.
 */
export function readInstructions(options: LanguageModelV3CallOptions): string | undefined {
  const blocks: string[] = []
  for (const message of options.prompt) {
    if (message.role !== "system") continue
    const text = systemText(message.content)
    const extracted = extractInstructions(text)
    if (extracted) blocks.push(extracted)
  }
  return blocks.length > 0 ? blocks.join("\n\n") : undefined
}

function systemText(content: unknown): string {
  if (typeof content === "string") return content
  if (!Array.isArray(content)) return ""
  return content
    .filter((part): part is { type: string; text: string } => typeof part === "object" && part !== null && part.type === "text" && typeof part.text === "string")
    .map((part) => part.text)
    .join("\n")
}

function extractInstructions(text: string): string | undefined {
  const start = text.indexOf("Instructions from: ")
  if (start === -1) return undefined
  const rest = text.slice(start)
  const footerCandidates = [
    rest.indexOf("\n\nToday's date:"),
    rest.indexOf("\n\nHere is some useful information"),
    rest.indexOf("\n<env>"),
  ].filter((index) => index !== -1)
  const end = footerCandidates.length > 0 ? Math.min(...footerCandidates) : rest.length
  const extracted = rest.slice(0, end).trim()
  return extracted.length > 0 ? extracted : undefined
}

function lastUserMessageIndex(options: LanguageModelV3CallOptions): number {
  for (let index = options.prompt.length - 1; index >= 0; index -= 1) {
    const message = options.prompt[index]
    if (message.role !== "user") continue
    const hasContent = message.content.some(
      (part) => (part.type === "text" && part.text.length > 0) || part.type === "file",
    )
    if (hasContent) return index
  }
  return -1
}

export function readPrompt(options: LanguageModelV3CallOptions): string {
  const index = lastUserMessageIndex(options)
  if (index === -1) return "[continue]"
  const message = options.prompt[index]
  if (message.role !== "user") return "[continue]"
  const parts = message.content
    .filter((part) => part.type === "text")
    .map((part) => part.text)
    .filter((text) => text.length > 0)
  const text = parts.join("\n")
  if (text.length > 0) return text
  return message.content.some((part) => part.type === "file") ? "[attachment]" : "[continue]"
}

/**
 * Extracts file/image attachments from the latest user turn as ACP content blocks.
 */
export function readAttachments(options: LanguageModelV3CallOptions): ContentBlock[] {
  const index = lastUserMessageIndex(options)
  if (index === -1) return []
  const message = options.prompt[index]
  if (message.role !== "user") return []
  const blocks: ContentBlock[] = []
  for (const part of message.content) {
    if (part.type !== "file") continue
    if (part.data instanceof URL || (typeof part.data === "string" && /^(https?|file):\/\//.test(part.data))) {
      blocks.push({
        type: "resource_link",
        uri: String(part.data),
        name: part.filename ?? "attachment",
        mimeType: part.mediaType,
      })
      continue
    }
    const data =
      part.data instanceof Uint8Array
        ? Buffer.from(part.data).toString("base64")
        : part.data.replace(/^data:[^;]+;base64,/, "")
    if (part.mediaType.startsWith("image/")) {
      blocks.push({ type: "image", mimeType: part.mediaType, data })
    } else if (part.mediaType.startsWith("audio/")) {
      blocks.push({ type: "audio", mimeType: part.mediaType, data })
    } else {
      blocks.push({
        type: "resource",
        resource: {
          uri: part.originalUrl ?? `file:///${part.filename ?? "attachment"}`,
          mimeType: part.mediaType,
          blob: data,
        },
      })
    }
  }
  return blocks
}

/**
 * Extracts prior user and assistant text turns before the latest user prompt so the ACP session
 * receives the clean OpenCode conversation context (and any `<conversation-checkpoint>`) without
 * raw tool-call/tool-result payloads.
 */
export function readHistory(options: LanguageModelV3CallOptions): AntigravitySession.HistoryMessage[] {
  const lastUserIndex = lastUserMessageIndex(options)
  if (lastUserIndex <= 0) return []
  const history: AntigravitySession.HistoryMessage[] = []
  for (const message of options.prompt.slice(0, lastUserIndex)) {
    if (message.role !== "user" && message.role !== "assistant") continue
    const text = formatMessage(message).trim()
    if (text.length > 0) history.push({ role: message.role, text })
  }
  return history
}

function formatMessage(message: Extract<LanguageModelV3Message, { role: "user" | "assistant" }>): string {
  const lines: string[] = []
  for (const part of message.content) {
    if (part.type === "text") {
      if (part.text.length > 0) lines.push(part.text)
    } else if (part.type === "file") {
      lines.push(`[file: ${part.filename ?? part.mediaType}]`)
    }
  }
  return lines.join("\n")
}

const MAX_TOOL_INPUT_CHARS = 400

function formatToolInput(args: unknown): string {
  if (args === undefined || args === null) return "{}"
  let serialized: string
  try {
    serialized = JSON.stringify(args) ?? "{}"
  } catch {
    return JSON.stringify({ _truncated: true, preview: String(args).slice(0, 250) })
  }
  if (serialized.length <= MAX_TOOL_INPUT_CHARS) return serialized
  if (typeof args === "object" && !Array.isArray(args)) {
    const compact: Record<string, unknown> = {}
    for (const [key, value] of Object.entries(args)) {
      if (typeof value === "string") {
        compact[key] = value.length > 120 ? `${value.slice(0, 120)}...` : value
      } else if (Array.isArray(value)) {
        compact[key] = `[array(${value.length})]`
      } else if (typeof value === "object" && value !== null) {
        compact[key] = "{...}"
      } else {
        compact[key] = value
      }
    }
    const compactJson = JSON.stringify(compact)
    if (compactJson.length <= MAX_TOOL_INPUT_CHARS) return compactJson
    return JSON.stringify({
      _truncated: true,
      keys: Object.keys(args).slice(0, 10),
      preview: `${serialized.slice(0, 240)}...`,
    })
  }
  return JSON.stringify({ _truncated: true, preview: `${serialized.slice(0, 300)}...` })
}

export interface Renderer {
  readonly push: (update: AntigravityACP.Update) => LanguageModelV3StreamPart[]
  /** The stream parts that settle the tool calls still running when the turn ends. */
  readonly end: () => LanguageModelV3StreamPart[]
}

interface Call {
  readonly toolName: string
  args: unknown
  title: string | undefined
  output: string | undefined
  settled: boolean
}

const TOOL_NAME_MAP: Record<string, string> = {
  read_file: "read",
  edit_file: "edit",
  replace_file_content: "edit",
  multi_replace_file_content: "edit",
  write_file: "write",
  write_to_file: "write",
  run_command: "bash",
  find_by_name: "glob",
  grep_search: "grep",
  list_dir: "list",
}

function mapToolName(name: string): string {
  return TOOL_NAME_MAP[name] ?? name
}

function mapToolArgs(toolName: string, args: unknown): unknown {
  if (typeof args !== "object" || args === null || Array.isArray(args)) return args
  const raw = args as Record<string, unknown>
  const mapped = mapToolName(toolName)
  if (mapped === "read") {
    const filePath = raw.filePath ?? raw.Path ?? raw.path ?? raw.TargetFile
    if (filePath !== undefined) {
      return {
        filePath,
        ...(raw.StartLine !== undefined ? { offset: raw.StartLine } : {}),
        ...(raw.EndLine !== undefined && typeof raw.StartLine === "number" && typeof raw.EndLine === "number"
          ? { limit: raw.EndLine - raw.StartLine + 1 }
          : {}),
      }
    }
  } else if (mapped === "edit") {
    const filePath = raw.filePath ?? raw.Path ?? raw.path ?? raw.TargetFile
    if (filePath !== undefined) {
      return {
        filePath,
        ...(raw.Target !== undefined || raw.TargetContent !== undefined || raw.oldString !== undefined
          ? { oldString: raw.oldString ?? raw.Target ?? raw.TargetContent }
          : {}),
        ...(raw.Replacement !== undefined || raw.ReplacementContent !== undefined || raw.newString !== undefined
          ? { newString: raw.newString ?? raw.Replacement ?? raw.ReplacementContent }
          : {}),
      }
    }
  } else if (mapped === "write") {
    const filePath = raw.filePath ?? raw.Path ?? raw.path ?? raw.TargetFile
    if (filePath !== undefined) {
      return {
        filePath,
        ...(raw.Content !== undefined || raw.CodeContent !== undefined || raw.content !== undefined
          ? { content: raw.content ?? raw.Content ?? raw.CodeContent }
          : {}),
      }
    }
  } else if (mapped === "bash") {
    const command = raw.command ?? raw.CommandLine
    if (command !== undefined) {
      return {
        command,
        ...(raw.description !== undefined || raw.toolSummary !== undefined
          ? { description: raw.description ?? raw.toolSummary }
          : {}),
      }
    }
  }
  return args
}

/**
 * The agent updates a tool call until it finishes, but OpenCode rejects a repeated call or result id.
 * So a call keeps the name it first had and is emitted with its result once, when it completes or
 * fails. The calls are provider executed: OpenCode has no tools with these names to run.
 */
export function makeRenderer(): Renderer {
  const calls = new Map<string, Call>()
  let textSeq = 0
  let reasoningSeq = 0
  let activeTextId: string | undefined
  let activeReasoningId: string | undefined

  const closeText = (parts: LanguageModelV3StreamPart[]) => {
    if (activeTextId === undefined) return
    parts.push({ type: "text-end", id: activeTextId })
    activeTextId = undefined
  }
  const closeReasoning = (parts: LanguageModelV3StreamPart[]) => {
    if (activeReasoningId === undefined) return
    parts.push({ type: "reasoning-end", id: activeReasoningId })
    activeReasoningId = undefined
  }

  const settle = (id: string, call: Call, status: string, isError: boolean): LanguageModelV3StreamPart[] => {
    call.settled = true
    const parts: LanguageModelV3StreamPart[] = []
    closeText(parts)
    closeReasoning(parts)
    const toolName = mapToolName(call.toolName)
    const mappedArgs = mapToolArgs(call.toolName, call.args)
    parts.push(
      {
        type: "tool-call",
        toolCallId: id,
        toolName,
        input: formatToolInput(mappedArgs),
        providerExecuted: true,
      },
      {
        type: "tool-result",
        toolCallId: id,
        toolName,
        result: call.output ?? call.title ?? status,
        isError,
      },
    )
    return parts
  }
  return {
    push: (update) => {
      if (update.kind === "message") {
        const parts: LanguageModelV3StreamPart[] = []
        closeReasoning(parts)
        if (activeTextId === undefined) {
          activeTextId = `text-${textSeq++}`
          parts.push({ type: "text-start", id: activeTextId })
        }
        parts.push({ type: "text-delta", id: activeTextId, delta: update.text })
        return parts
      }
      if (update.kind === "thought") {
        const parts: LanguageModelV3StreamPart[] = []
        closeText(parts)
        if (activeReasoningId === undefined) {
          activeReasoningId = `reasoning-${reasoningSeq++}`
          parts.push({ type: "reasoning-start", id: activeReasoningId })
        }
        parts.push({ type: "reasoning-delta", id: activeReasoningId, delta: update.text })
        return parts
      }
      const reported = update.call
      let call = calls.get(reported.toolCallId)
      if (!call) {
        call = {
          toolName: reported.toolName ?? reported.title ?? "unknown",
          args: reported.args,
          title: reported.title,
          output: reported.output,
          settled: false,
        }
        calls.set(reported.toolCallId, call)
      } else if (!call.settled) {
        if (reported.args !== undefined) call.args = reported.args
        if (reported.title !== undefined) call.title = reported.title
        if (reported.output !== undefined) call.output = reported.output
      }
      if (call.settled) return []
      if (reported.status === "completed") return settle(reported.toolCallId, call, "completed", false)
      if (reported.status === "failed") return settle(reported.toolCallId, call, "failed", true)
      return []
    },
    end: () => {
      const parts: LanguageModelV3StreamPart[] = []
      closeText(parts)
      closeReasoning(parts)
      for (const [id, call] of calls) {
        if (!call.settled) parts.push(...settle(id, call, "incomplete", true))
      }
      return parts
    },
  }
}

/** A turn cut off by its budget, or refused, must not look like a normal finish. */
export function finishReason(stopReason: string): LanguageModelV3FinishReason {
  const unified =
    stopReason === "end_turn"
      ? "stop"
      : stopReason === "max_tokens" || stopReason === "max_turn_requests"
        ? "length"
        : stopReason === "refusal"
          ? "content-filter"
          : "other"
  return { unified, raw: stopReason }
}

// agy acp manages its own context window and reports cumulative multi-step totals; cap reported
// input/cacheRead so OpenCode does not falsely trigger auto-compaction after a tool-heavy turn.
const MAX_REPORTED_INPUT_TOKENS = 150_000
const MAX_REPORTED_CACHE_READ_TOKENS = 150_000

function usage(reported: AntigravityACP.Usage | undefined) {
  const input = Math.min(reported?.input ?? 0, MAX_REPORTED_INPUT_TOKENS)
  const cacheRead = Math.min(reported?.cacheRead ?? 0, MAX_REPORTED_CACHE_READ_TOKENS)
  return {
    inputTokens: {
      total: input,
      noCache: input,
      cacheRead,
      cacheWrite: reported?.cacheWrite ?? 0,
    },
    outputTokens: {
      total: reported?.output ?? 0,
      text: reported?.output ?? 0,
      reasoning: reported?.thought ?? 0,
    },
  }
}
