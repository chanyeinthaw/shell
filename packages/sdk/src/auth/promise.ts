import { Effect, ManagedRuntime, Option } from 'effect'
import * as Auth from '../Auth.ts'
const runtime = ManagedRuntime.make(Auth.live)
export const user = () =>
  runtime.runPromise(
    Effect.gen(function* () {
      return Option.getOrNull(yield* (yield* Auth.Auth).user)
    }),
  )
export const getToken = () =>
  runtime.runPromise(
    Effect.gen(function* () {
      return yield* (yield* Auth.Auth).token
    }),
  )
