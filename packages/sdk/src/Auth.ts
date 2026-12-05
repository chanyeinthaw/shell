import { Context, Effect, Layer, Option, Schema } from 'effect'
import * as Bridge from './Bridge.ts'
import { IdentityToken, User } from './schemas.ts'
import type { ShellError } from './ShellError.ts'
import { decodeReply } from './decodeReply.ts'

export interface Interface {
  readonly user: Effect.Effect<Option.Option<User>, ShellError>
  readonly token: Effect.Effect<IdentityToken, ShellError>
}
export class Auth extends Context.Service<Auth, Interface>()('@shell/sdk/Auth') {}
const user = decodeReply(Schema.NullOr(User))
const token = decodeReply(IdentityToken)
export const layer = Layer.effect(
  Auth,
  Effect.gen(function* () {
    const bridge = yield* Bridge.Bridge
    return Auth.of({
      user: user(bridge.call('auth.user', {})).pipe(Effect.map(Option.fromNullishOr)),
      token: token(bridge.call('auth.getToken', {})),
    })
  }),
)
export const live = layer.pipe(Layer.provide(Bridge.layer))
