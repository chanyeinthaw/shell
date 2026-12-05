import { Effect, ManagedRuntime } from 'effect'
import * as Activities from '../Activities.ts'

const runtime = ManagedRuntime.make(Activities.live)
const use = <A, E>(f: (activities: Activities.Interface) => Effect.Effect<A, E>) =>
  Effect.gen(function* () {
    return yield* f(yield* Activities.Activities)
  })

/** Promise API for this app's Live Activities. Failures reject with `ShellError`. */
export const activities = {
  start: (content: Activities.ActivityContent) =>
    runtime.runPromise(use(service => service.start(content))),
  update: (id: string, content: Activities.ActivityContent) =>
    runtime.runPromise(use(service => service.update(id, content))),
  end: (id: string) => runtime.runPromise(use(service => service.end(id))),
  list: () => runtime.runPromise(use(service => service.list)),
}
