import type { McpServer } from "@agentclientprotocol/sdk"
import type { Mcp } from "@opencode/plugin/effect"
import { define } from "@opencode/plugin/effect/plugin"
import type { AssertInput } from "@opencode/plugin/permission"
import { statSync } from "node:fs"
import { Effect, Exit, Option, Schema, Stream } from "effect"
import { AntigravityAISDK } from "./aisdk.js"
import { AntigravityACP } from "./antigravity/acp.js"
import { AntigravitySession } from "./antigravity/session.js"
import { AntigravityProvider } from "./provider.js"
import { syncAgyHooks } from "./agy-hook-sync.js"
import { AntigravitySessionHooks } from "./session-hooks.js"

// Standalone plugin replacement for OpenCode core's `which` helper.
const available = (name: string): boolean => {
  const extensions = process.platform === "win32" ? [".exe", ".cmd", ""] : [""]
  for (const directory of (process.env.PATH ?? "").split(":")) {
    for (const extension of extensions) {
      try {
        if (statSync(`${directory}/${name}${extension}`).isFile()) return true
      } catch {
        // Not in this directory.
      }
    }
  }
  return false
}

const toAcpMcpServers = (entries: readonly [string, Mcp.ServerConfig][]): McpServer[] => {
  const servers: McpServer[] = []
  for (const [name, config] of entries) {
    if (config.disabled) continue
    if (config.type !== "local") {
      // RemoteConfig does not distinguish ACP "http" vs "sse" transports or map OpenCode OAuth settings.
      continue
    }
    const [command, ...args] = config.command
    if (!command) continue
    const env = Object.entries(config.environment ?? {}).map(([envName, value]) => ({ name: envName, value }))
    servers.push({ name, command, args, env })
  }
  return servers
}

export const ID = "opencode.provider.antigravity"

const COMMANDS_KEY = "commands"
const SESSION_KEY_PREFIX = "session:"

const PersistedSessionSchema = Schema.Struct({
  acpSessionId: Schema.String,
  lastUserIndex: Schema.optional(Schema.Number),
  lastUserText: Schema.optional(Schema.String),
})

export const make = define({
  id: ID,
  effect: Effect.fn("Antigravity.Plugin")(function* (ctx) {
    // The CLI runs on this machine, so a remote workspace cannot use it.
    if (ctx.location.workspaceID !== undefined) return

    // Sync shell-command hooks authored in OpenCode into agy CLI's `.agents/hooks.json`.
    try {
      syncAgyHooks(ctx.location.directory)
    } catch (error) {
      yield* Effect.logWarning("Antigravity: could not sync agy hooks", error)
    }

    const context = yield* Effect.context<never>()
    const run = Effect.runPromiseWith(context)
    let mcpServers: McpServer[] = []
    yield* ctx.mcp.transform((editor) => {
      mcpServers = toAcpMcpServers(editor.list())
    })
    const savedCommands = Schema.decodeUnknownOption(Schema.Array(AntigravityACP.Command))(
      yield* ctx.storage.get(COMMANDS_KEY),
    )
    let commands: readonly AntigravityACP.Command[] = Option.getOrElse(savedCommands, () => [])
    yield* ctx.command.transform((editor) => {
      for (const cmd of commands) {
        editor.add({
          name: `agy-${cmd.name}`,
          description: cmd.description,
          execute: (input) => {
            const arg = input.prompt.text.trim()
            const text = arg.length > 0 ? `/${cmd.name} ${arg}` : `/${cmd.name}`
            return ctx.session
              .prompt({
                sessionID: input.sessionID,
                text,
                files: input.prompt.files,
                delivery: input.delivery,
              })
              .pipe(Effect.asVoid)
          },
        })
      }
    })
    const known = AntigravityProvider.groups(yield* AntigravityProvider.cached(ctx))
    const session = AntigravitySession.make({
      directory: ctx.location.directory,
      initial: known,
      mcpServers: () => mcpServers,
      assert: (check) =>
        run(Effect.exit(ctx.permission.assert(check as AssertInput))).then(Exit.isSuccess, () => false),
      onModels: (groups) =>
        void run(
          Effect.gen(function* () {
            yield* AntigravityProvider.remember(ctx, groups)
            yield* ctx.provider.reload()
          }).pipe(Effect.catchCause((cause) => Effect.logWarning("Antigravity: could not update the models", cause))),
        ),
      onCommands: (reported) => {
        if (JSON.stringify(reported) === JSON.stringify(commands)) return
        commands = reported
        void run(
          Effect.gen(function* () {
            yield* ctx.storage.set(COMMANDS_KEY, [...reported])
            yield* ctx.command.reload()
          }).pipe(Effect.catchCause((cause) => Effect.logWarning("Antigravity: could not update the commands", cause))),
        )
      },
      loadSession: (sessionID) =>
        run(
          ctx.storage.get(`${SESSION_KEY_PREFIX}${sessionID}`).pipe(
            Effect.map((raw) => {
              const decoded = Option.getOrUndefined(Schema.decodeUnknownOption(PersistedSessionSchema)(raw))
              if (!decoded) return undefined
              return {
                acpSessionId: decoded.acpSessionId,
                lastUserIndex: decoded.lastUserIndex,
                lastUserText: decoded.lastUserText,
              }
            }),
          ),
        ),
      saveSession: (sessionID, state) =>
        run(
          state
            ? ctx.storage.set(`${SESSION_KEY_PREFIX}${sessionID}`, {
                acpSessionId: state.acpSessionId,
                ...(state.lastUserIndex !== undefined ? { lastUserIndex: state.lastUserIndex } : {}),
                ...(state.lastUserText !== undefined ? { lastUserText: state.lastUserText } : {}),
              })
            : ctx.storage.remove(`${SESSION_KEY_PREFIX}${sessionID}`),
        ),
    })
    yield* Effect.addFinalizer(() => Effect.promise(() => session.close()))

    yield* AntigravityProvider.register(ctx, session.groups)
    yield* AntigravityAISDK.register(ctx, session)
    yield* AntigravitySessionHooks.register(ctx)
    yield* ctx.event.subscribe({ types: ["session.deleted"] }).pipe(
      Stream.runForEach((event) => Effect.promise(() => session.remove(event.data.sessionID))),
      Effect.forkScoped({ startImmediately: true }),
    )

    // With a cached model list the CLI waits for the first turn. Without one it is asked now, and only
    // when it is installed, so a machine without it logs nothing.
    if (known.length > 0 || !available("agy")) return
    yield* Effect.tryPromise(() => session.refresh()).pipe(
      Effect.catch((error) => Effect.logWarning("Antigravity: could not list the models", error)),
      Effect.forkScoped,
    )
  }),
})

export const AntigravityPlugin = make
export default make
