import { Effect, Fiber, ManagedRuntime, Stream } from 'effect'
import * as SpeechModels from '../SpeechModels.ts'

/** Promise wrapper over the `SpeechModels` Effect service for apps that don't use Effect. */
const runtime = ManagedRuntime.make(SpeechModels.live)

const use = <A, E>(f: (service: SpeechModels.Interface) => Effect.Effect<A, E>) =>
  Effect.gen(function* () {
    return yield* f(yield* SpeechModels.SpeechModels)
  })

export const speechModels = {
  status: () => runtime.runPromise(use(service => service.status)),
  /** Resolves when the full model pack is installed. */
  install: () => runtime.runPromise(use(service => service.install)),
  cancel: () => runtime.runPromise(use(service => service.cancel)),
  remove: () => runtime.runPromise(use(service => service.remove)),
  /** Subscribes to status/progress updates. Returns an unsubscribe function. */
  progress: (listener: (status: SpeechModels.Status) => void) => {
    const fiber = runtime.runFork(
      use(service =>
        Stream.runForEach(service.progress, status => Effect.sync(() => listener(status))),
      ),
    )
    return () => {
      runtime.runFork(Fiber.interrupt(fiber))
    }
  },
}
