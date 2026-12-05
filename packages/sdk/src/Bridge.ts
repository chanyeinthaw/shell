import { Context, Effect, Layer, Option, PubSub, Schema, Stream } from 'effect'
import { ShellError, ShellErrorCode } from './ShellError.ts'

/**
 * Raw transport to the Shell host. Each call posts `{ method, params }` to the
 * `shell` WKScriptMessageHandlerWithReply and resolves with the native reply.
 * Native → JS events arrive through `window.__shell.emit`, installed when this layer builds.
 *
 * Method names mirror `NativeBridge.swift`; keep both in sync.
 */

/** JSON as it crosses WebKit's message boundary. */
export type Json = string | number | boolean | null | ReadonlyArray<Json> | JsonObject
export interface JsonObject {
  readonly [key: string]: Json | undefined
}

/** One event pushed by the host, before its payload is decoded. */
export interface HostEvent {
  readonly name: string
  readonly payload: Json
}

interface MessageHandler {
  postMessage(message: { readonly method: string; readonly params: JsonObject }): Promise<Json>
}

declare global {
  interface Window {
    webkit?: { messageHandlers?: { shell?: MessageHandler } }
    __shell?: { emit(event: string, payload: Json): void }
  }
}

/** Native rejections carry a JSON-encoded `{ code, message }` as the error message. */
const NativeFailure = Schema.Struct({
  code: ShellErrorCode,
  message: Schema.optional(Schema.String),
})
const decodeNativeFailure = Schema.decodeUnknownOption(Schema.fromJsonString(NativeFailure))

const toShellError = (cause: unknown): ShellError => {
  const raw = cause instanceof Error ? cause.message : String(cause)
  return Option.match(decodeNativeFailure(raw), {
    onNone: () => new ShellError({ code: 'failed', message: raw }),
    onSome: ({ code, message }) => new ShellError({ code, message: message ?? code }),
  })
}

const unavailable = new ShellError({ code: 'unavailable', message: 'Not running inside Shell' })

export interface Interface {
  /** True inside the Shell host. Outside it (e.g. `vite dev` in a desktop browser) every call fails `unavailable`. */
  readonly available: boolean
  readonly call: (method: string, params: JsonObject) => Effect.Effect<Json, ShellError>
  /** Every event the host emits, in order. */
  readonly events: Stream.Stream<HostEvent>
}

export class Bridge extends Context.Service<Bridge, Interface>()('@shell/sdk/Bridge') {}

// Independent SDK runtimes must all receive events from the one WebKit callback.
const listeners = new Set<(event: HostEvent) => void>()

export const layer = Layer.effect(
  Bridge,
  Effect.gen(function* () {
    const handler = window.webkit?.messageHandlers?.shell
    const pubsub = yield* PubSub.unbounded<HostEvent>()
    const listener = (event: HostEvent) => {
      PubSub.publishUnsafe(pubsub, event)
    }
    listeners.add(listener)
    yield* Effect.addFinalizer(() =>
      Effect.sync(() => {
        listeners.delete(listener)
      }),
    )
    window.__shell = {
      emit: (name, payload) => {
        for (const notify of listeners) notify({ name, payload })
      },
    }

    const call = Effect.fn('Bridge.call')(function* (method: string, params: JsonObject) {
      if (!handler) return yield* unavailable
      return yield* Effect.tryPromise({
        // oxlint-disable-next-line unicorn/require-post-message-target-origin -- WebKit message handler, not window.postMessage
        try: () => handler.postMessage({ method, params }),
        catch: toShellError,
      })
    })

    return Bridge.of({ available: handler !== undefined, call, events: Stream.fromPubSub(pubsub) })
  }),
)
