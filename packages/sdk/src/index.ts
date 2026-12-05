/**
 * Typed client for the Snail host bridge.
 *
 * The host registers a `snail` WKScriptMessageHandlerWithReply. Every call posts
 * `{ method, params }` and resolves with the native reply. Native → JS events
 * arrive through `window.__snail.emit`, which this module installs on import.
 *
 * Outside Snail (e.g. `vite dev` in a desktop browser) calls reject with
 * `SnailError("unavailable")` and fire-and-forget calls are no-ops.
 */

export type SnailErrorCode = "cancelled" | "unavailable" | "denied" | "failed"

export class SnailError extends Error {
  override readonly name = "SnailError"
  constructor(
    readonly code: SnailErrorCode,
    message: string = code,
  ) {
    super(message)
  }
}

export type ColorScheme = "light" | "dark"

/** Events the host pushes into the app. */
export interface SnailEvents {
  /** A deep link or notification tap targeted this app while it was already open. */
  open: { path: string }
  appearance: ColorScheme
  visibility: "foreground" | "background"
}

export interface NotificationRequest {
  /** Scoped to the app; scheduling an existing id replaces it. */
  id: string
  title: string
  body?: string
  at: Date
  /** Route opened when the notification is tapped. Defaults to "/". */
  path?: string
}

/**
 * Wire contract: method name → [params, result].
 * `NativeBridge.swift` switches on these names; keep both in sync.
 */
interface BridgeMethods {
  "ui.alert": [{ title: string; message?: string }, null]
  "ui.confirm": [{ title: string; message?: string; destructive?: boolean }, boolean]
  "ui.prompt": [{ title: string; message?: string; placeholder?: string; secure?: boolean }, string | null]
  "ui.actionSheet": [{ title?: string; actions: readonly string[]; destructive?: string }, string | null]
  "ui.toast": [{ message: string; kind?: "success" | "error" }, null]
  "ui.share": [{ url?: string; text?: string }, null]
  "haptics.impact": [{ style: "light" | "medium" | "heavy" }, null]
  "haptics.notify": [{ kind: "success" | "warning" | "error" }, null]
  "haptics.selection": [Record<string, never>, null]
  "chrome.setTitle": [{ title: string }, null]
  "app.info": [Record<string, never>, { id: string; name: string; version: string; hostApi: number }]
  "app.close": [Record<string, never>, null]
  "app.openURL": [{ url: string }, null]
  "secure.get": [{ key: string }, string | null]
  "secure.set": [{ key: string; value: string }, null]
  "secure.delete": [{ key: string }, null]
  "net.fetch": [WireRequest, WireResponse]
  "scan.qr": [Record<string, never>, string | null]
  "auth.biometric": [{ reason: string }, boolean]
  "notifications.schedule": [{ id: string; title: string; body?: string; at: number; path?: string }, null]
  "notifications.cancel": [{ id: string }, null]
}

type Method = keyof BridgeMethods
type Params<M extends Method> = BridgeMethods[M][0]
type Result<M extends Method> = BridgeMethods[M][1]

interface WireRequest {
  url: string
  method: string
  headers: Record<string, string>
  /** base64; absent for bodiless requests. */
  body?: string
}

interface WireResponse {
  url: string
  status: number
  statusText: string
  headers: Record<string, string>
  /** base64 */
  body: string
}

interface MessageHandler {
  postMessage(message: { method: Method; params: unknown }): Promise<unknown>
}

declare global {
  interface Window {
    webkit?: { messageHandlers?: { snail?: MessageHandler } }
    __snail?: { emit(event: string, payload: unknown): void }
  }
}

const handler = () => window.webkit?.messageHandlers?.snail

/** Native rejections arrive as a JSON-encoded `{ code, message }` string. */
const toSnailError = (error: unknown): SnailError => {
  const raw = error instanceof Error ? error.message : String(error)
  try {
    const { code, message } = JSON.parse(raw) as { code: SnailErrorCode; message?: string }
    return new SnailError(code, message)
  } catch {
    return new SnailError("failed", raw)
  }
}

const call = async <M extends Method>(method: M, params: Params<M>): Promise<Result<M>> => {
  const h = handler()
  if (!h) throw new SnailError("unavailable", "Not running inside Snail")
  try {
    return (await h.postMessage({ method, params })) as Result<M>
  } catch (error) {
    throw toSnailError(error)
  }
}

/** For calls whose result nobody awaits (haptics, chrome). */
const fire = <M extends Method>(method: M, params: Params<M>): void => {
  call(method, params).catch(() => {})
}

const listeners = new Map<keyof SnailEvents, Set<(payload: never) => void>>()

window.__snail = {
  emit(event, payload) {
    listeners.get(event as keyof SnailEvents)?.forEach((cb) => cb(payload as never))
  },
}

const bytesToBase64 = (bytes: Uint8Array) => {
  let binary = ""
  for (let i = 0; i < bytes.length; i += 0x8000) {
    binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  }
  return btoa(binary)
}

const base64ToBytes = (b64: string) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0))

export const snail = {
  ui: {
    alert: (o: Params<"ui.alert">) => call("ui.alert", o).then(() => {}),
    confirm: (o: Params<"ui.confirm">) => call("ui.confirm", o),
    prompt: (o: Params<"ui.prompt">) => call("ui.prompt", o),
    /** Resolves with the chosen action, or `null` when dismissed. */
    actionSheet: <const T extends string>(o: { title?: string; actions: readonly T[]; destructive?: NoInfer<T> }) =>
      call("ui.actionSheet", o) as Promise<T | null>,
    toast: (o: Params<"ui.toast">) => call("ui.toast", o).then(() => {}),
    share: (o: Params<"ui.share">) => call("ui.share", o).then(() => {}),
  },
  haptics: {
    impact: (style: Params<"haptics.impact">["style"] = "light") => fire("haptics.impact", { style }),
    notify: (kind: Params<"haptics.notify">["kind"]) => fire("haptics.notify", { kind }),
    selection: () => fire("haptics.selection", {}),
  },
  chrome: {
    setTitle: (title: string) => fire("chrome.setTitle", { title }),
  },
  app: {
    info: () => call("app.info", {}),
    close: () => fire("app.close", {}),
    /** Opens in Safari (or the app that owns the URL scheme). */
    openURL: (url: string) => call("app.openURL", { url }).then(() => {}),
  },
  /** Keychain storage, scoped to this app and removed on uninstall. */
  secure: {
    get: (key: string) => call("secure.get", { key }),
    set: (key: string, value: string) => call("secure.set", { key, value }).then(() => {}),
    delete: (key: string) => call("secure.delete", { key }).then(() => {}),
  },
  net: {
    /**
     * `fetch` routed through URLSession, so CORS does not apply.
     * Bodies cross the bridge as base64 and responses are not streamed.
     */
    fetch: async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
      const request = new Request(input, init)
      const body = request.body ? new Uint8Array(await request.arrayBuffer()) : undefined
      const res = await call("net.fetch", {
        url: request.url,
        method: request.method,
        headers: Object.fromEntries(request.headers),
        body: body && bytesToBase64(body),
      })
      // Response forbids a body on null-body statuses.
      const nullBody = [101, 204, 205, 304].includes(res.status)
      const response = new Response(nullBody ? null : base64ToBytes(res.body), {
        status: res.status,
        statusText: res.statusText,
        headers: res.headers,
      })
      Object.defineProperty(response, "url", { value: res.url })
      return response
    },
  },
  scan: {
    /** Resolves with the payload, or `null` when cancelled. */
    qr: () => call("scan.qr", {}),
  },
  auth: {
    /** Face ID / Touch ID with passcode fallback. Resolves `false` when the user fails or cancels. */
    biometric: (reason: string) => call("auth.biometric", { reason }),
  },
  notifications: {
    schedule: ({ at, ...rest }: NotificationRequest) =>
      call("notifications.schedule", { ...rest, at: at.getTime() }).then(() => {}),
    cancel: (id: string) => call("notifications.cancel", { id }).then(() => {}),
  },
  /** Subscribe to a host event. Returns an unsubscribe function. */
  on<E extends keyof SnailEvents>(event: E, cb: (payload: SnailEvents[E]) => void): () => void {
    const set = listeners.get(event) ?? new Set()
    listeners.set(event, set)
    set.add(cb as (payload: never) => void)
    return () => set.delete(cb as (payload: never) => void)
  },
  /** True when running inside the Snail host. */
  get available() {
    return handler() !== undefined
  },
}

export type Snail = typeof snail
