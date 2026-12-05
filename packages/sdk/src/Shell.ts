import { Context, Effect, Layer } from 'effect'
import * as Bridge from './Bridge.ts'
import * as Native from './Native.ts'
import * as Auth from './Auth.ts'
import * as Storage from './Storage.ts'

export type {
  AlertOptions,
  ConfirmOptions,
  PromptOptions,
  ActionSheetOptions,
  ToastOptions,
  ShareOptions,
  NotificationRequest,
  Region,
  CameraOptions,
} from './Native.ts'

/** Aggregate convenience service. Domain entry points also work independently. */
export interface Interface extends Omit<Native.Interface, 'biometric'> {
  readonly auth: Auth.Interface & { readonly biometric: Native.Interface['biometric'] }
  readonly storage: Storage.Database
}
export class Shell extends Context.Service<Shell, Interface>()('@shell/sdk/Shell') {}
export const layer = Layer.effect(
  Shell,
  Effect.gen(function* () {
    const native = yield* Native.Native
    const auth = yield* Auth.Auth
    const storage = yield* Storage.Storage
    return Shell.of({
      ...native,
      auth: { ...auth, biometric: native.biometric },
      storage: storage.database,
    })
  }),
)
export const live = layer.pipe(
  Layer.provideMerge(Layer.mergeAll(Native.layer, Auth.layer, Storage.layer)),
  Layer.provide(Bridge.layer),
)
