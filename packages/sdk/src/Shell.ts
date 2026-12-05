import { Context, Effect, FiberHandle, Layer, Option, Ref, Result, Schema, Stream } from 'effect'
import * as Base64 from 'effect/encoding/Base64'
import * as Bridge from './Bridge.ts'
import { measure, trackElement } from './regionTracking.ts'
import {
  AppInfo,
  events,
  IdentityToken,
  Photo,
  User,
  WireResponse,
  type EventName,
  type EventPayload,
  type Facing,
  type Rect,
  type Symbology,
} from './schemas.ts'
import { ShellError } from './ShellError.ts'

export interface AlertOptions {
  readonly title: string
  readonly message?: string
}

export interface ConfirmOptions {
  readonly title: string
  readonly message?: string
  readonly destructive?: boolean
}

export interface PromptOptions {
  readonly title: string
  readonly message?: string
  readonly placeholder?: string
  readonly secure?: boolean
}

export interface ActionSheetOptions<T extends string> {
  readonly title?: string
  readonly actions: ReadonlyArray<T>
  readonly destructive?: NoInfer<T>
}

export interface ToastOptions {
  readonly message: string
  readonly kind?: 'success' | 'error'
}

export interface ShareOptions {
  readonly url?: string
  readonly text?: string
}

export interface NotificationRequest {
  /** Scoped to the app; scheduling an existing id replaces it. */
  readonly id: string
  readonly title: string
  readonly body?: string
  readonly at: Date
  /** Route opened when the notification is tapped. Defaults to "/". */
  readonly path?: string
}

/** An element is tracked through scroll, resize and keyboard changes; a Rect stays fixed. */
export type Region = HTMLElement | Rect

export interface CameraOptions {
  /** Default "back". */
  readonly facing?: Facing
  /** Detect codes and emit `camera.code` events. Omit for a plain camera. */
  readonly detect?: ReadonlyArray<Symbology>
  /** Detection region. Defaults to the full preview. */
  readonly region?: Region
}

export interface Interface {
  /** True inside the Shell host. Outside it every call fails `unavailable` and feedback calls do nothing. */
  readonly available: boolean
  readonly ui: {
    readonly alert: (options: AlertOptions) => Effect.Effect<void, ShellError>
    readonly confirm: (options: ConfirmOptions) => Effect.Effect<boolean, ShellError>
    /** `None` when cancelled. */
    readonly prompt: (options: PromptOptions) => Effect.Effect<Option.Option<string>, ShellError>
    /** The chosen action, or `None` when dismissed. */
    readonly actionSheet: <const T extends string>(
      options: ActionSheetOptions<T>,
    ) => Effect.Effect<Option.Option<T>, ShellError>
    readonly toast: (options: ToastOptions) => Effect.Effect<void, ShellError>
    readonly share: (options: ShareOptions) => Effect.Effect<void, ShellError>
  }
  /** Best-effort feedback: never fails. */
  readonly haptics: {
    readonly impact: (style?: 'light' | 'medium' | 'heavy') => Effect.Effect<void>
    readonly notify: (kind: 'success' | 'warning' | 'error') => Effect.Effect<void>
    readonly selection: Effect.Effect<void>
  }
  readonly chrome: {
    /** Best-effort: never fails. */
    readonly setTitle: (title: string) => Effect.Effect<void>
  }
  readonly app: {
    readonly info: Effect.Effect<AppInfo, ShellError>
    /** Ends this app's session. Best-effort: never fails. */
    readonly close: Effect.Effect<void>
    /** Opens in Safari, or the app that owns the URL scheme. */
    readonly openURL: (url: string) => Effect.Effect<void, ShellError>
  }
  /** Keychain storage, scoped to this app and removed on uninstall. */
  readonly secure: {
    readonly get: (key: string) => Effect.Effect<Option.Option<string>, ShellError>
    readonly set: (key: string, value: string) => Effect.Effect<void, ShellError>
    readonly remove: (key: string) => Effect.Effect<void, ShellError>
  }
  readonly scan: {
    /** Modal QR scanner. `None` when cancelled. */
    readonly qr: Effect.Effect<Option.Option<string>, ShellError>
  }
  readonly auth: {
    /** The signed-in Shell user. */
    readonly user: Effect.Effect<Option.Option<User>, ShellError>
    /** Five-minute identity token for this app's backend. The host supplies the audience. */
    readonly token: Effect.Effect<IdentityToken, ShellError>
    /** Face ID / Touch ID with passcode fallback. `false` when the user fails or cancels. */
    readonly biometric: (reason: string) => Effect.Effect<boolean, ShellError>
  }
  readonly notifications: {
    readonly schedule: (request: NotificationRequest) => Effect.Effect<void, ShellError>
    readonly cancel: (id: string) => Effect.Effect<void, ShellError>
  }
  /**
   * Live camera beneath the app's web view. Make the page background transparent where
   * the camera should show. Only one app can use the camera at a time.
   */
  readonly camera: {
    /** Fails `denied` without permission, `unavailable` without a camera. */
    readonly start: (options?: CameraOptions) => Effect.Effect<void, ShellError>
    readonly stop: Effect.Effect<void, ShellError>
    /** `quality` is JPEG quality, 0–1 (default 0.9). */
    readonly capture: (quality?: number) => Effect.Effect<Photo, ShellError>
    readonly setFacing: (facing: Facing) => Effect.Effect<void, ShellError>
    /** Fails `unavailable` on the front camera. */
    readonly setTorch: (on: boolean) => Effect.Effect<void, ShellError>
    /** Clamped to what the device supports. */
    readonly setZoom: (factor: number) => Effect.Effect<void, ShellError>
    /** `null` = full preview. */
    readonly setRegion: (region: Region | null) => Effect.Effect<void, ShellError>
    readonly active: Effect.Effect<boolean>
  }
  /** Payloads of one host event, decoded. */
  readonly events: <E extends EventName>(name: E) => Stream.Stream<EventPayload<E>>
  /**
   * `fetch` routed through URLSession, so CORS does not apply. Bodies cross the bridge as
   * base64 and responses are not streamed. Prefer the `HttpClient` from `ShellHttpClient`.
   */
  readonly fetch: typeof globalThis.fetch
}

export class Shell extends Context.Service<Shell, Interface>()('@shell/sdk/Shell') {}

const decodeBoolean = Schema.decodeUnknownEffect(Schema.Boolean)
const decodeOptionalString = Schema.decodeUnknownEffect(Schema.NullOr(Schema.String))
const decodeAppInfo = Schema.decodeUnknownEffect(AppInfo)
const decodeOptionalUser = Schema.decodeUnknownEffect(Schema.NullOr(User))
const decodeIdentityToken = Schema.decodeUnknownEffect(IdentityToken)
const decodePhoto = Schema.decodeUnknownEffect(Photo)
const decodeWireResponse = Schema.decodeUnknownEffect(WireResponse)
type EventDecoders = {
  readonly [E in EventName]: (payload: Bridge.Json) => Option.Option<EventPayload<E>>
}
const eventDecoders: EventDecoders = {
  open: Schema.decodeUnknownOption(events.open),
  'camera.code': Schema.decodeUnknownOption(events['camera.code']),
  appearance: Schema.decodeUnknownOption(events.appearance),
  visibility: Schema.decodeUnknownOption(events.visibility),
}

/** Decodes a bridge reply. A mismatch means the host and SDK disagree on the contract. */
const decoded =
  <A>(decode: (reply: Bridge.Json) => Effect.Effect<A, Schema.SchemaError>) =>
  (reply: Effect.Effect<Bridge.Json, ShellError>): Effect.Effect<A, ShellError> =>
    reply.pipe(
      Effect.flatMap(decode),
      Effect.catchTags({
        SchemaError: error =>
          Effect.fail(
            new ShellError({
              code: 'failed',
              message: `Unexpected reply from Shell: ${error.message}`,
            }),
          ),
      }),
    )

/** Response forbids a body on these statuses. */
const nullBodyStatuses = new Set([101, 204, 205, 304])

export const layer = Layer.effect(
  Shell,
  Effect.gen(function* () {
    const bridge = yield* Bridge.Bridge
    const call = bridge.call

    const context = yield* Effect.context<never>()
    const cameraActive = yield* Ref.make(false)
    const tracking = yield* FiberHandle.make<void>()

    const sendRegion = (rect: Rect) =>
      Effect.ignore(call('camera.setRegion', { region: { ...rect } }))

    /** Sends the region's current rect and, for an element, keeps it in sync until replaced or stopped. */
    const applyRegion = Effect.fn('Shell.camera.applyRegion')(function* (
      region: Region | null | undefined,
      send: (rect: Rect | null) => Effect.Effect<Bridge.Json, ShellError>,
    ) {
      yield* FiberHandle.clear(tracking)
      if (region instanceof HTMLElement) {
        yield* send(measure(region))
        yield* FiberHandle.run(tracking, Stream.runForEach(trackElement(region), sendRegion))
      } else {
        yield* send(region ?? null)
      }
    })

    const cameraStopped = Effect.andThen(FiberHandle.clear(tracking), Ref.set(cameraActive, false))

    // The host stops the camera itself when the app closes or another app takes it.
    yield* bridge.events.pipe(
      Stream.filter(event => event.name === 'camera.stopped'),
      Stream.runForEach(() => cameraStopped),
      Effect.forkScoped,
    )

    const fetchEffect = Effect.fn('Shell.fetch')(function* (request: Request) {
      const body = request.body
        ? Base64.encode(new Uint8Array(yield* Effect.promise(() => request.arrayBuffer())))
        : undefined
      const reply = yield* decoded(decodeWireResponse)(
        call('net.fetch', {
          url: request.url,
          method: request.method,
          headers: Object.fromEntries(request.headers),
          body,
        }),
      )
      const bytes = Result.getOrElse(Base64.decode(reply.body), () => new Uint8Array())
      const response = new Response(
        nullBodyStatuses.has(reply.status) ? null : new Uint8Array(bytes),
        {
          status: reply.status,
          statusText: reply.statusText,
          headers: reply.headers,
        },
      )
      Object.defineProperty(response, 'url', { value: reply.url })
      return response
    })

    return Shell.of({
      available: bridge.available,
      ui: {
        alert: Effect.fn('Shell.ui.alert')(function* (options: AlertOptions) {
          yield* call('ui.alert', { ...options })
        }),
        confirm: Effect.fn('Shell.ui.confirm')(function* (options: ConfirmOptions) {
          return yield* decoded(decodeBoolean)(call('ui.confirm', { ...options }))
        }),
        prompt: Effect.fn('Shell.ui.prompt')(function* (options: PromptOptions) {
          return Option.fromNullishOr(
            yield* decoded(decodeOptionalString)(call('ui.prompt', { ...options })),
          )
        }),
        actionSheet: <const T extends string>(options: ActionSheetOptions<T>) =>
          decoded(decodeOptionalString)(
            call('ui.actionSheet', {
              title: options.title,
              actions: options.actions,
              destructive: options.destructive,
            }),
          ).pipe(
            Effect.map(choice =>
              Option.fromNullishOr(options.actions.find(action => action === choice)),
            ),
            Effect.withSpan('Shell.ui.actionSheet'),
          ),
        toast: Effect.fn('Shell.ui.toast')(function* (options: ToastOptions) {
          yield* call('ui.toast', { ...options })
        }),
        share: Effect.fn('Shell.ui.share')(function* (options: ShareOptions) {
          yield* call('ui.share', { ...options })
        }),
      },
      haptics: {
        impact: (style = 'light') => Effect.ignore(call('haptics.impact', { style })),
        notify: kind => Effect.ignore(call('haptics.notify', { kind })),
        selection: Effect.ignore(call('haptics.selection', {})),
      },
      chrome: {
        setTitle: title => Effect.ignore(call('chrome.setTitle', { title })),
      },
      app: {
        info: decoded(decodeAppInfo)(call('app.info', {})),
        close: Effect.ignore(call('app.close', {})),
        openURL: Effect.fn('Shell.app.openURL')(function* (url: string) {
          yield* call('app.openURL', { url })
        }),
      },
      secure: {
        get: Effect.fn('Shell.secure.get')(function* (key: string) {
          return Option.fromNullishOr(
            yield* decoded(decodeOptionalString)(call('secure.get', { key })),
          )
        }),
        set: Effect.fn('Shell.secure.set')(function* (key: string, value: string) {
          yield* call('secure.set', { key, value })
        }),
        remove: Effect.fn('Shell.secure.remove')(function* (key: string) {
          yield* call('secure.delete', { key })
        }),
      },
      scan: {
        qr: Effect.map(decoded(decodeOptionalString)(call('scan.qr', {})), Option.fromNullishOr),
      },
      auth: {
        user: Effect.map(decoded(decodeOptionalUser)(call('auth.user', {})), Option.fromNullishOr),
        token: decoded(decodeIdentityToken)(call('auth.getToken', {})),
        biometric: Effect.fn('Shell.auth.biometric')(function* (reason: string) {
          return yield* decoded(decodeBoolean)(call('auth.biometric', { reason }))
        }),
      },
      notifications: {
        schedule: Effect.fn('Shell.notifications.schedule')(function* (
          request: NotificationRequest,
        ) {
          yield* call('notifications.schedule', {
            id: request.id,
            title: request.title,
            body: request.body,
            at: request.at.getTime(),
            path: request.path,
          })
        }),
        cancel: Effect.fn('Shell.notifications.cancel')(function* (id: string) {
          yield* call('notifications.cancel', { id })
        }),
      },
      camera: {
        start: Effect.fn('Shell.camera.start')(function* (options: CameraOptions = {}) {
          yield* applyRegion(options.region, rect =>
            call('camera.start', {
              facing: options.facing ?? 'back',
              detect: options.detect ?? [],
              region: rect && { ...rect },
            }),
          )
          yield* Ref.set(cameraActive, true)
        }),
        stop: Effect.gen(function* () {
          yield* cameraStopped
          yield* call('camera.stop', {})
        }).pipe(Effect.withSpan('Shell.camera.stop')),
        capture: Effect.fn('Shell.camera.capture')(function* (quality = 0.9) {
          return yield* decoded(decodePhoto)(call('camera.capture', { quality }))
        }),
        setFacing: Effect.fn('Shell.camera.setFacing')(function* (facing: Facing) {
          yield* call('camera.setFacing', { facing })
        }),
        setTorch: Effect.fn('Shell.camera.setTorch')(function* (on: boolean) {
          yield* call('camera.setTorch', { on })
        }),
        setZoom: Effect.fn('Shell.camera.setZoom')(function* (factor: number) {
          yield* call('camera.setZoom', { factor })
        }),
        setRegion: Effect.fn('Shell.camera.setRegion')(function* (region: Region | null) {
          yield* applyRegion(region, rect =>
            call('camera.setRegion', { region: rect && { ...rect } }),
          )
        }),
        active: Ref.get(cameraActive),
      },
      events: <E extends EventName>(name: E) =>
        bridge.events.pipe(
          Stream.filter(event => event.name === name),
          Stream.filterMap(event =>
            Result.fromOption(eventDecoders[name](event.payload), () => event.name),
          ),
        ),
      fetch: (input, init) => Effect.runPromiseWith(context)(fetchEffect(new Request(input, init))),
    })
  }),
)

/** `Shell` wired to the real bridge. */
export const live = layer.pipe(Layer.provide(Bridge.layer))
