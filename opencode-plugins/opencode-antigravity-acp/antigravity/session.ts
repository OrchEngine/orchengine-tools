export * as AntigravitySession from "./session.js"

import type {
  ContentBlock,
  CreateElicitationRequest,
  CreateElicitationResponse,
  McpServer,
  RequestPermissionRequest,
  RequestPermissionResponse,
} from "@agentclientprotocol/sdk"
import type { AntigravityACP } from "./acp.js"
import { AntigravityCatalog } from "./catalog.js"

/**
 * One CLI runs for the plugin, started on first use, and each OpenCode session gets its own CLI
 * conversation so sessions never continue each other's. A request outside a session, such as a
 * title, runs in a throwaway conversation. When the CLI dies, the next turn starts a new one.
 */
export interface Interface {
  readonly groups: () => readonly AntigravityCatalog.Group[]
  readonly refresh: () => Promise<readonly AntigravityCatalog.Group[]>
  readonly run: (
    request: Request,
    onUpdate: (update: AntigravityACP.Update) => void,
    signal: AbortSignal,
  ) => Promise<AntigravityACP.Turn>
  readonly remove: (sessionID: string) => Promise<void>
  readonly close: () => Promise<void>
}

export interface HistoryMessage {
  readonly role: "user" | "assistant" | "tool"
  readonly text: string
}

export interface PersistedSession {
  readonly acpSessionId: string
  readonly lastUserIndex: number | undefined
  readonly lastUserText: string | undefined
}

export interface Request {
  readonly sessionID?: string
  /** The OpenCode agent running the turn, whose permission rules apply. */
  readonly agent?: string
  /** What the request is for. Only "primary" requests continue the session's conversation. */
  readonly kind?: string
  /** The OpenCode model id, the CLI's model without its effort level. */
  readonly model: string
  /** The CLI's model id the variant names, when one was picked. */
  readonly slug?: string
  /** The effort level the variant names, when one was picked. */
  readonly effort?: string
  readonly prompt: string
  readonly instructions?: string
  readonly history?: readonly HistoryMessage[]
  readonly attachments?: readonly ContentBlock[]
}

export interface PermissionCheck {
  readonly sessionID: string
  readonly agent?: string
  readonly action: string
  readonly resources: readonly string[]
  readonly metadata: Record<string, unknown>
}

/** A question the agent asked during a turn, already tied to the OpenCode session that owns it. */
export interface QuestionRequest {
  readonly sessionID: string
  readonly agent?: string
  readonly request: CreateElicitationRequest
}

/** The part of the ACP client the sessions use, so tests can run without the CLI. */
export interface Connection {
  readonly closed: Promise<void>
  readonly newSession: (cwd: string, mcpServers?: McpServer[]) => Promise<AntigravityACP.Session>
  readonly resume?: (sessionId: string, cwd: string, mcpServers?: McpServer[]) => Promise<AntigravityACP.Session>
  readonly setModel: (sessionId: string, modelId: string) => Promise<void>
  readonly closeSession: (sessionId: string) => Promise<void>
  readonly prompt: (
    sessionId: string,
    prompt: string | readonly ContentBlock[],
    onUpdate: (update: AntigravityACP.Update) => void,
    signal?: AbortSignal,
  ) => Promise<AntigravityACP.Turn>
  readonly close: () => Promise<void>
}

export interface Options {
  readonly directory: string
  readonly initial?: readonly AntigravityCatalog.Group[]
  /** Returns the MCP servers to attach when opening a new CLI session. */
  readonly mcpServers?: () => readonly McpServer[]
  /**
   * Asks OpenCode whether the agent may do something. Resolves true when the session's rules allow
   * it, or the user approved it.
   */
  readonly assert?: (check: PermissionCheck) => Promise<boolean>
  /** Shows the agent's questions to the user and returns the answer. */
  readonly askQuestion?: (question: QuestionRequest) => Promise<CreateElicitationResponse>
  /** Called when the CLI reports a model list that differs from the one known so far. */
  readonly onModels?: (groups: readonly AntigravityCatalog.Group[]) => void
  /** Called when the CLI advertises slash commands for a session. */
  readonly onCommands?: (commands: readonly AntigravityACP.Command[]) => void
  /** Restores a previously saved ACP session id for an OpenCode session. */
  readonly loadSession?: (sessionID: string) => Promise<PersistedSession | undefined>
  /** Saves or clears the ACP session mapping for an OpenCode session. */
  readonly saveSession?: (sessionID: string, state: PersistedSession | undefined) => Promise<void>
  readonly connect?: (options: AntigravityACP.Options) => Promise<Connection>
}

interface Conversation {
  sessionId: string
  slug: string | undefined
  initialized: boolean
  lastUserIndex: number | undefined
  lastUserText: string | undefined
  lastAgent: string | undefined
  /** The turns of one OpenCode session run one after another. */
  queue: Promise<unknown>
}

interface Owner {
  readonly sessionID: string
  readonly agent: string | undefined
}

export const make = (options: Options): Interface => {
  const connect = options.connect ?? startCLI
  let groups: readonly AntigravityCatalog.Group[] = options.initial ?? []
  let client: Promise<Connection> | undefined
  // The conversations belong to the CLI that opened them, so they go when it goes.
  const conversations = new Map<string, Promise<Conversation>>()
  // Who a CLI conversation runs for, so its permission requests are checked against the right rules.
  const owners = new Map<string, Owner>()

  const forget = (stale: Promise<Connection>) => {
    if (client !== stale) return
    client = undefined
    conversations.clear()
    owners.clear()
  }

  const permit = async (request: RequestPermissionRequest): Promise<RequestPermissionResponse> => {
    const owner = owners.get(request.sessionId)
    if (!owner || !options.assert) return choose(request, false)
    const allowed = await options
      .assert({ sessionID: owner.sessionID, agent: owner.agent, ...toPermission(request) })
      .catch(() => false)
    return choose(request, allowed)
  }

  const elicit = async (request: CreateElicitationRequest): Promise<CreateElicitationResponse> => {
    // A question is only shown while its OpenCode session owns a turn; anything else is declined.
    const acpSessionId = "sessionId" in request && typeof request.sessionId === "string" ? request.sessionId : undefined
    const owner = acpSessionId === undefined ? undefined : owners.get(acpSessionId)
    if (!owner || !options.askQuestion) return { action: "decline" }
    return options
      .askQuestion({ sessionID: owner.sessionID, agent: owner.agent, request })
      .catch(() => ({ action: "cancel" as const }))
  }

  const ensure = () => {
    if (client) return client
    const started = connect({
      cwd: options.directory,
      permission: permit,
      onCommands: options.onCommands,
      onElicitation: elicit,
    })
    client = started
    started.then(
      (connection) => connection.closed.then(() => forget(started)),
      () => forget(started),
    )
    return started
  }

  const recordModels = (session: AntigravityACP.Session) => {
    const reported = AntigravityCatalog.group(session.models)
    if (reported.length > 0 && !same(reported, groups)) {
      groups = reported
      options.onModels?.(reported)
    }
    return session
  }

  const open = async (connection: Connection) => {
    const servers = options.mcpServers ? [...options.mcpServers()] : []
    return recordModels(await connection.newSession(options.directory, servers))
  }

  const slugOf = (request: Request) =>
    request.slug ?? AntigravityCatalog.resolveSlug(groups, request.model, request.effort) ?? request.model

  const startConversation = async (connection: Connection, sessionID: string): Promise<Conversation> => {
    const saved = options.loadSession && connection.resume ? await options.loadSession(sessionID).catch(() => undefined) : undefined
    if (saved && connection.resume) {
      const servers = options.mcpServers ? [...options.mcpServers()] : []
      const resumed = await connection.resume(saved.acpSessionId, options.directory, servers).catch(() => undefined)
      if (resumed) {
        recordModels(resumed)
        return {
          sessionId: resumed.sessionId,
          slug: resumed.currentModel,
          initialized: true,
          lastUserIndex: saved.lastUserIndex,
          lastUserText: saved.lastUserText,
          lastAgent: undefined,
          queue: Promise.resolve(),
        }
      }
    }
    const session = await open(connection)
    return {
      sessionId: session.sessionId,
      slug: session.currentModel,
      initialized: false,
      lastUserIndex: undefined,
      lastUserText: undefined,
      lastAgent: undefined,
      queue: Promise.resolve(),
    }
  }

  const conversation = (connection: Connection, sessionID: string) => {
    const existing = conversations.get(sessionID)
    if (existing) return existing
    const opened = startConversation(connection, sessionID)
    conversations.set(sessionID, opened)
    opened.catch(() => {
      if (conversations.get(sessionID) === opened) conversations.delete(sessionID)
    })
    return opened
  }

  const turn = async (
    connection: Connection,
    chat: Conversation,
    request: Request,
    onUpdate: (update: AntigravityACP.Update) => void,
    signal: AbortSignal,
    sessionID?: string,
  ) => {
    if (sessionID !== undefined && needsReset(chat, request.history)) {
      const staleSessionId = chat.sessionId
      owners.delete(staleSessionId)
      await connection.closeSession(staleSessionId).catch(() => {})
      const fresh = await open(connection)
      chat.sessionId = fresh.sessionId
      chat.slug = fresh.currentModel
      chat.initialized = false
      chat.lastUserIndex = undefined
      chat.lastUserText = undefined
      chat.lastAgent = undefined
      owners.set(chat.sessionId, { sessionID, agent: request.agent })
    }
    const slug = slugOf(request)
    if (slug !== chat.slug) {
      await connection.setModel(chat.sessionId, slug)
      chat.slug = slug
    }
    const sections: string[] = []
    if (!chat.initialized && request.instructions) {
      sections.push(`<host-instructions>\n${request.instructions}\n</host-instructions>`)
    }
    const agentHint = formatAgentHint(chat, request.agent)
    if (agentHint) sections.push(agentHint)
    const unseen = selectUnseenHistory(chat, request.history)
    if (unseen.length > 0) {
      const historyText = unseen.map((msg) => `${HISTORY_LABELS[msg.role]}: ${msg.text}`).join("\n")
      sections.push(`<conversation-history>\n${historyText}\n</conversation-history>`)
    }
    sections.push(request.prompt)
    const text = sections.join("\n\n")
    const payload: string | readonly ContentBlock[] =
      request.attachments && request.attachments.length > 0 ? [{ type: "text", text }, ...request.attachments] : text
    const result = await connection.prompt(chat.sessionId, payload, onUpdate, signal)
    chat.initialized = true
    chat.lastUserIndex = request.history?.length ?? 0
    chat.lastUserText = request.prompt
    chat.lastAgent = request.agent
    if (sessionID !== undefined) {
      void options
        .saveSession?.(sessionID, {
          acpSessionId: chat.sessionId,
          lastUserIndex: chat.lastUserIndex,
          lastUserText: chat.lastUserText,
        })
        .catch(() => {})
    }
    return result
  }

  return {
    groups: () => groups,
    refresh: async () => {
      const connection = await ensure()
      const session = await open(connection)
      await connection.closeSession(session.sessionId).catch(() => {})
      return groups
    },
    run: async (request, onUpdate, signal) => {
      const connection = await ensure()
      const sessionID = request.sessionID
      if (sessionID === undefined || (request.kind !== undefined && request.kind !== "primary")) {
        // A request outside the conversation gets one of its own, with no one to approve its tools.
        const session = await open(connection)
        const chat: Conversation = {
          sessionId: session.sessionId,
          slug: session.currentModel,
          initialized: false,
          lastUserIndex: undefined,
          lastUserText: undefined,
          lastAgent: undefined,
          queue: Promise.resolve(),
        }
        try {
          return await turn(connection, chat, request, onUpdate, signal)
        } finally {
          await connection.closeSession(session.sessionId).catch(() => {})
        }
      }
      const chat = await conversation(connection, sessionID)
      const result = chat.queue.then(() => {
        owners.set(chat.sessionId, { sessionID, agent: request.agent })
        return turn(connection, chat, request, onUpdate, signal, sessionID)
      })
      chat.queue = result.catch(() => {})
      return result
    },
    remove: async (sessionID) => {
      const existing = conversations.get(sessionID)
      conversations.delete(sessionID)
      await options.saveSession?.(sessionID, undefined).catch(() => {})
      if (!existing) return
      const chat = await existing.catch(() => undefined)
      if (!chat) return
      owners.delete(chat.sessionId)
      const connection = await client?.catch(() => undefined)
      await connection?.closeSession(chat.sessionId).catch(() => {})
    },
    close: async () => {
      const current = client
      if (!current) return
      forget(current)
      const connection = await current.catch(() => undefined)
      await connection?.close()
    },
  }
}

/**
 * The OpenCode permission a request asks for.
 *
 * The agent names what kind of thing a tool does, and that maps onto the actions OpenCode's rules
 * are written for, so a rule that asks before edits also asks before the agent's edits.
 */
export function toPermission(request: RequestPermissionRequest): Omit<PermissionCheck, "sessionID" | "agent"> {
  const call = request.toolCall
  const kind = call.kind ?? "other"
  const action = ACTIONS[kind] ?? "antigravity"
  const paths = (call.locations ?? []).map((location) => location.path).filter((path) => path.length > 0)
  const command = kind === "execute" ? commandOf(call.rawInput) : undefined
  const resources = paths.length > 0 ? paths : command !== undefined ? [command] : call.title ? [call.title] : ["*"]
  return {
    action,
    resources,
    metadata: { title: call.title ?? undefined, kind, rawInput: call.rawInput },
  }
}

export function choose(request: RequestPermissionRequest, allowed: boolean): RequestPermissionResponse {
  const kinds = allowed ? (["allow_once", "allow_always"] as const) : (["reject_once", "reject_always"] as const)
  for (const kind of kinds) {
    const option = request.options.find((candidate) => candidate.kind === kind)
    if (option) return { outcome: { outcome: "selected", optionId: option.optionId } }
  }
  return { outcome: { outcome: "cancelled" } }
}

const ACTIONS: Record<string, string> = {
  read: "read",
  search: "grep",
  edit: "edit",
  delete: "edit",
  move: "edit",
  execute: "bash",
  fetch: "webfetch",
}

function commandOf(input: unknown) {
  if (typeof input !== "object" || input === null) return undefined
  const command = (input as { command?: unknown }).command
  if (typeof command === "string" && command.length > 0) return command
  if (Array.isArray(command) && command.every((part) => typeof part === "string")) return command.join(" ")
  return undefined
}

function same(left: readonly AntigravityCatalog.Group[], right: readonly AntigravityCatalog.Group[]) {
  return JSON.stringify(left) === JSON.stringify(right)
}

const HISTORY_LABELS: Record<HistoryMessage["role"], string> = {
  user: "User",
  assistant: "Assistant",
  tool: "Tool",
}

/**
 * Returns true when an active ACP conversation's anchor no longer matches OpenCode's prompt history
 * (e.g. after `/compact` or rewind), meaning the ACP session should be closed and recreated so
 * Antigravity frees its stale context window.
 */
export function needsReset(
  chat: { readonly initialized: boolean; readonly lastUserIndex: number | undefined; readonly lastUserText: string | undefined },
  history: readonly HistoryMessage[] | undefined,
): boolean {
  if (!chat.initialized || history === undefined) return false
  return (
    chat.lastUserIndex === undefined ||
    chat.lastUserIndex >= history.length ||
    history[chat.lastUserIndex].role !== "user" ||
    history[chat.lastUserIndex].text !== chat.lastUserText
  )
}

function formatAgentHint(
  chat: { readonly initialized: boolean; readonly lastAgent: string | undefined },
  agent: string | undefined,
): string | undefined {
  if (agent === "plan" && (!chat.initialized || chat.lastAgent !== "plan")) {
    return "<host-agent>\nActive OpenCode agent: plan (read-only planning mode). Do not edit files or run mutating commands; investigate and propose a plan.\n</host-agent>"
  }
  if (chat.lastAgent === "plan" && agent && agent !== "plan") {
    return `<host-agent>\nActive OpenCode agent: ${agent} (execution mode enabled).\n</host-agent>`
  }
  return undefined
}

/**
 * Picks the portion of `history` the active ACP conversation has not seen yet:
 * - Fresh ACP sessions receive the full prior history (e.g. switching from OpenCode or after restart).
 * - Returning to an active ACP session after turns on another OpenCode provider receives only the
 *   intervening turns starting at the next user turn after the last Antigravity prompt.
 * - Normal consecutive Antigravity turns receive nothing extra.
 */
export function selectUnseenHistory(
  chat: { readonly initialized: boolean; readonly lastUserIndex: number | undefined; readonly lastUserText: string | undefined },
  history: readonly HistoryMessage[] | undefined,
): readonly HistoryMessage[] {
  if (!history || history.length === 0) return []
  if (!chat.initialized) return history
  if (
    chat.lastUserIndex !== undefined &&
    chat.lastUserIndex < history.length &&
    history[chat.lastUserIndex].role === "user" &&
    history[chat.lastUserIndex].text === chat.lastUserText
  ) {
    for (let i = chat.lastUserIndex + 1; i < history.length; i += 1) {
      if (history[i].role === "user") return history.slice(i)
    }
    return []
  }
  return history
}

// Loaded on first use, and stubbed on workerd, which cannot spawn the CLI.
const startCLI = async (options: AntigravityACP.Options): Promise<Connection> => {
  const { AntigravityACPClient } = await import("./acp-client.js")
  return AntigravityACPClient.Client.start(options)
}
