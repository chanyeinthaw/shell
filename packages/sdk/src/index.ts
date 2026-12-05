/**
 * Typed client for the Shell host bridge.
 *
 * The host registers a `shell` WKScriptMessageHandlerWithReply. Every call posts
 * `{ method, params }` and resolves with the native reply. Native → JS events
 * arrive through `window.__shell.emit`, which this module installs on import.
 *
 * Outside Shell (e.g. `vite dev` in a desktop browser) calls reject with
 * `ShellError("unavailable")` and fire-and-forget calls are no-ops.
 */

export type ShellErrorCode = "cancelled" | "unavailable" | "denied" | "failed"

export class ShellError extends Error {
  override readonly name = "ShellError"
  constructor(
    readonly code: ShellErrorCode,
    message: string = code,
  ) {
    super(message)
  }
}

export type ColorScheme = "light" | "dark"

/** Events the host pushes into the app. */
export interface ShellEvents {
  /** A deep link or notification tap targeted this app while it was already open. */
  open: { path: string }
  /** A code entered the camera's detection region. Fires once per appearance. */
  "camera.code": { value: string; symbology: Symbology }
  appearance: ColorScheme
  /** Changes when this app is shown or hidden, or Shell enters the foreground or background. */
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

/** CSS px, relative to the viewport. */
export interface Rect {
  x: number
  y: number
  width: number
  height: number
}

export type Symbology = "qr" | "ean13" | "code128" | "pdf417"
export type Facing = "back" | "front"

export interface CameraOptions {
  /** Default "back". */
  facing?: Facing
  /** Detect codes and emit `camera.code` events. Omit for a plain camera. */
  detect?: Symbology[]
  /**
   * Detection region. An element is tracked through scroll, resize and keyboard changes;
   * a Rect stays fixed until `setRegion`. Defaults to the full preview.
   */
  region?: HTMLElement | Rect
}

export interface Photo {
  /** Same-origin URL (`miniapp://<id>/__shell/files/<uuid>.jpg`) usable in <img> and fetch(). Deleted when the app closes. */
  url: string
  width: number
  height: number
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
  "auth.user": [Record<string, never>, { id: string } | null]
  "auth.getToken": [Record<string, never>, { token: string; expiresAt: number; user: { id: string } }]
  "auth.biometric": [{ reason: string }, boolean]
  "notifications.schedule": [{ id: string; title: string; body?: string; at: number; path?: string }, null]
  "notifications.cancel": [{ id: string }, null]
  "camera.start": [{ facing: Facing; detect: Symbology[]; region: Rect | null }, null]
  "camera.stop": [Record<string, never>, null]
  "camera.capture": [{ quality: number }, Photo]
  "camera.setFacing": [{ facing: Facing }, null]
  "camera.setTorch": [{ on: boolean }, null]
  "camera.setZoom": [{ factor: number }, null]
  /** `null` = full preview; an empty rect pauses detection. */
  "camera.setRegion": [{ region: Rect | null }, null]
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
    webkit?: { messageHandlers?: { shell?: MessageHandler } }
    __shell?: { emit(event: string, payload: unknown): void }
  }
}

const handler = () => window.webkit?.messageHandlers?.shell

/** Native rejections arrive as a JSON-encoded `{ code, message }` string. */
const toShellError = (error: unknown): ShellError => {
  const raw = error instanceof Error ? error.message : String(error)
  try {
    const { code, message } = JSON.parse(raw) as { code: ShellErrorCode; message?: string }
    return new ShellError(code, message)
  } catch {
    return new ShellError("failed", raw)
  }
}

const call = async <M extends Method>(method: M, params: Params<M>): Promise<Result<M>> => {
  const h = handler()
  if (!h) throw new ShellError("unavailable", "Not running inside Shell")
  try {
    return (await h.postMessage({ method, params })) as Result<M>
  } catch (error) {
    throw toShellError(error)
  }
}

/** For calls whose result nobody awaits (haptics, chrome). */
const fire = <M extends Method>(method: M, params: Params<M>): void => {
  call(method, params).catch(() => {})
}

const listeners = new Map<keyof ShellEvents, Set<(payload: never) => void>>()

window.__shell = {
  emit(event, payload) {
    // Internal: the host stopped the camera itself (app closed, or another app took the camera).
    if (event === "camera.stopped") return cameraStopped()
    listeners.get(event as keyof ShellEvents)?.forEach((cb) => cb(payload as never))
  },
}

// MARK: Camera region tracking

const EMPTY: Rect = { x: 0, y: 0, width: 0, height: 0 }

/** Element's box in the visible viewport (what the native preview shows), clipped; empty when off-screen. */
const measure = (el: HTMLElement): Rect => {
  const box = el.getBoundingClientRect()
  const vv = window.visualViewport
  const [ox, oy] = [vv?.offsetLeft ?? 0, vv?.offsetTop ?? 0]
  const [vw, vh] = [vv?.width ?? window.innerWidth, vv?.height ?? window.innerHeight]
  const left = Math.max(box.left - ox, 0)
  const top = Math.max(box.top - oy, 0)
  const right = Math.min(box.right - ox, vw)
  const bottom = Math.min(box.bottom - oy, vh)
  return right > left && bottom > top ? { x: left, y: top, width: right - left, height: bottom - top } : EMPTY
}

const sameRect = (a: Rect, b: Rect) =>
  a.x === b.x && a.y === b.y && a.width === b.width && a.height === b.height

/**
 * Re-measures `el` at most once per animation frame on scroll (capture phase, so nested scrollers count),
 * window and visual-viewport changes and element resizes, sending `camera.setRegion` only on change.
 * Stops itself, pausing detection, when the element leaves the DOM.
 */
const trackElement = (el: HTMLElement, initial: Rect): (() => void) => {
  let last = initial
  let frame = 0
  const update = () => {
    frame = 0
    if (!el.isConnected) {
      stopTracking()
      void call("camera.setRegion", { region: EMPTY }).catch(() => {})
      return
    }
    const next = measure(el)
    if (sameRect(next, last)) return
    last = next
    void call("camera.setRegion", { region: next }).catch(() => {})
  }
  const schedule = () => {
    frame ||= requestAnimationFrame(update)
  }
  const options = { capture: true, passive: true } as const
  const resize = new ResizeObserver(schedule)
  resize.observe(el)
  window.addEventListener("scroll", schedule, options)
  window.addEventListener("resize", schedule)
  window.visualViewport?.addEventListener("resize", schedule)
  window.visualViewport?.addEventListener("scroll", schedule)
  return () => {
    cancelAnimationFrame(frame)
    resize.disconnect()
    window.removeEventListener("scroll", schedule, options)
    window.removeEventListener("resize", schedule)
    window.visualViewport?.removeEventListener("resize", schedule)
    window.visualViewport?.removeEventListener("scroll", schedule)
  }
}

let cameraActive = false
let untrack: (() => void) | null = null

function stopTracking() {
  untrack?.()
  untrack = null
}

function cameraStopped() {
  cameraActive = false
  stopTracking()
}

/** Resolves a region to what crosses the bridge, and starts tracking when it's an element. */
const applyRegion = (region: HTMLElement | Rect | null | undefined): { rect: Rect | null; track: () => void } => {
  if (region instanceof HTMLElement) {
    const rect = measure(region)
    return { rect, track: () => (untrack = trackElement(region, rect)) }
  }
  return { rect: region ?? null, track: () => {} }
}

const bytesToBase64 = (bytes: Uint8Array) => {
  let binary = ""
  for (let i = 0; i < bytes.length; i += 0x8000) {
    binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  }
  return btoa(binary)
}

const base64ToBytes = (b64: string) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0))

export const shell = {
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
    /** Ends this app's session. The host's X button returns home and respects `runsInBackground`. */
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
    /** The signed-in Shell user, or null. */
    user: () => call("auth.user", {}),
    /** Five-minute identity token for this app's backend. The host supplies the audience. */
    getToken: () => call("auth.getToken", {}),
    /** Face ID / Touch ID with passcode fallback. Resolves `false` when the user fails or cancels. */
    biometric: (reason: string) => call("auth.biometric", { reason }),
  },
  notifications: {
    schedule: ({ at, ...rest }: NotificationRequest) =>
      call("notifications.schedule", { ...rest, at: at.getTime() }).then(() => {}),
    cancel: (id: string) => call("notifications.cancel", { id }).then(() => {}),
  },
  /**
   * Live camera rendered beneath the app's web view. Make the page background transparent
   * where the camera should show. Only one app can use the camera at a time.
   */
  camera: {
    /** Rejects `denied` without permission, `unavailable` without a camera. */
    start: async ({ facing = "back", detect = [], region }: CameraOptions = {}) => {
      stopTracking()
      const { rect, track } = applyRegion(region)
      await call("camera.start", { facing, detect, region: rect })
      cameraActive = true
      track()
    },
    stop: async () => {
      cameraStopped()
      await call("camera.stop", {})
    },
    /** `quality` is JPEG quality, 0–1 (default 0.9). */
    capture: ({ quality = 0.9 }: { quality?: number } = {}) => call("camera.capture", { quality }),
    setFacing: (facing: Facing) => call("camera.setFacing", { facing }).then(() => {}),
    /** Rejects `unavailable` on the front camera. */
    setTorch: (on: boolean) => call("camera.setTorch", { on }).then(() => {}),
    /** Clamped to what the device supports. */
    setZoom: (factor: number) => call("camera.setZoom", { factor }).then(() => {}),
    /** `null` = full preview. */
    setRegion: async (region: HTMLElement | Rect | null) => {
      stopTracking()
      const { rect, track } = applyRegion(region)
      await call("camera.setRegion", { region: rect })
      track()
    },
    get active() {
      return cameraActive
    },
  },
  /** Subscribe to a host event. Returns an unsubscribe function. */
  on<E extends keyof ShellEvents>(event: E, cb: (payload: ShellEvents[E]) => void): () => void {
    const set = listeners.get(event) ?? new Set()
    listeners.set(event, set)
    set.add(cb as (payload: never) => void)
    return () => set.delete(cb as (payload: never) => void)
  },
  /** True when running inside the Shell host. */
  get available() {
    return handler() !== undefined
  },
}

export type Shell = typeof shell
