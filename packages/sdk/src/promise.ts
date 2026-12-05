import { Effect, Fiber, ManagedRuntime, Option, Stream } from 'effect'
import type {
  AppInfo,
  EventName,
  EventPayload,
  Facing,
  IdentityToken,
  Photo,
  User,
} from './schemas.ts'
import * as Shell from './Shell.ts'
import { database } from './storage/promise.ts'
import type { ShellError } from './ShellError.ts'

/**
 * Promise wrappers over the `Shell` service for apps that don't use Effect. Failures reject with
 * `ShellError`; values that may be absent resolve to `null`. Feedback calls (haptics, title,
 * close) return nothing and never fail.
 */

const runtime = ManagedRuntime.make(Shell.live)

const withShell = <A, E>(use: (shell: Shell.Interface) => Effect.Effect<A, E>) =>
  Effect.gen(function* () {
    return yield* use(yield* Shell.Shell)
  })

const run = <A>(use: (shell: Shell.Interface) => Effect.Effect<A, ShellError>) =>
  runtime.runPromise(withShell(use))

const fire = (use: (shell: Shell.Interface) => Effect.Effect<void>) => {
  runtime.runFork(withShell(use))
}

const orNull = <A>(option: Option.Option<A>) => Option.getOrNull(option)

export const shell = {
  storage: database,
  get available(): boolean {
    return runtime.runSync(withShell(s => Effect.succeed(s.available)))
  },
  ui: {
    alert: (options: Shell.AlertOptions): Promise<void> => run(s => s.ui.alert(options)),
    confirm: (options: Shell.ConfirmOptions): Promise<boolean> => run(s => s.ui.confirm(options)),
    prompt: (options: Shell.PromptOptions): Promise<string | null> =>
      run(s => Effect.map(s.ui.prompt(options), orNull)),
    actionSheet: <const T extends string>(
      options: Shell.ActionSheetOptions<T>,
    ): Promise<T | null> => run(s => Effect.map(s.ui.actionSheet(options), orNull)),
    toast: (options: Shell.ToastOptions): Promise<void> => run(s => s.ui.toast(options)),
    share: (options: Shell.ShareOptions): Promise<void> => run(s => s.ui.share(options)),
  },
  haptics: {
    impact: (style?: 'light' | 'medium' | 'heavy'): void => fire(s => s.haptics.impact(style)),
    notify: (kind: 'success' | 'warning' | 'error'): void => fire(s => s.haptics.notify(kind)),
    selection: (): void => fire(s => s.haptics.selection),
  },
  chrome: {
    setTitle: (title: string): void => fire(s => s.chrome.setTitle(title)),
  },
  app: {
    info: (): Promise<AppInfo> => run(s => s.app.info),
    close: (): void => fire(s => s.app.close),
    openURL: (url: string): Promise<void> => run(s => s.app.openURL(url)),
  },
  secure: {
    get: (key: string): Promise<string | null> => run(s => Effect.map(s.secure.get(key), orNull)),
    set: (key: string, value: string): Promise<void> => run(s => s.secure.set(key, value)),
    remove: (key: string): Promise<void> => run(s => s.secure.remove(key)),
  },
  net: {
    /** `fetch` without CORS, through Shell's native networking. */
    fetch: (input: RequestInfo | URL, init?: RequestInit): Promise<Response> =>
      run(s => Effect.promise(() => s.fetch(input, init))),
  },
  scan: {
    qr: (): Promise<string | null> => run(s => Effect.map(s.scan.qr, orNull)),
  },
  auth: {
    user: (): Promise<User | null> => run(s => Effect.map(s.auth.user, orNull)),
    getToken: (): Promise<IdentityToken> => run(s => s.auth.token),
    biometric: (reason: string): Promise<boolean> => run(s => s.auth.biometric(reason)),
  },
  notifications: {
    schedule: (request: Shell.NotificationRequest): Promise<void> =>
      run(s => s.notifications.schedule(request)),
    cancel: (id: string): Promise<void> => run(s => s.notifications.cancel(id)),
  },
  camera: {
    start: (options?: Shell.CameraOptions): Promise<void> => run(s => s.camera.start(options)),
    stop: (): Promise<void> => run(s => s.camera.stop),
    capture: (quality?: number): Promise<Photo> => run(s => s.camera.capture(quality)),
    setFacing: (facing: Facing): Promise<void> => run(s => s.camera.setFacing(facing)),
    setTorch: (on: boolean): Promise<void> => run(s => s.camera.setTorch(on)),
    setZoom: (factor: number): Promise<void> => run(s => s.camera.setZoom(factor)),
    setRegion: (region: Shell.Region | null): Promise<void> => run(s => s.camera.setRegion(region)),
    get active(): boolean {
      return runtime.runSync(withShell(s => s.camera.active))
    },
  },
  /** Subscribe to a host event. Returns an unsubscribe function. */
  on: <E extends EventName>(
    name: E,
    listener: (payload: EventPayload<E>) => void,
  ): (() => void) => {
    const fiber = runtime.runFork(
      withShell(s =>
        Stream.runForEach(s.events(name), payload => Effect.sync(() => listener(payload))),
      ),
    )
    return () => {
      runtime.runFork(Fiber.interrupt(fiber))
    }
  },
}
