import { Effect, Fiber, ManagedRuntime, Stream } from 'effect'
import * as Speech from '../Speech.ts'

const runtime = ManagedRuntime.make(Speech.live)
const use = <A, E>(f: (speech: Speech.Interface) => Effect.Effect<A, E>) =>
  Effect.gen(function* () {
    return yield* f(yield* Speech.Speech)
  })
const run = <A, E>(f: (speech: Speech.Interface) => Effect.Effect<A, E>) =>
  runtime.runPromise(use(f))

const subscribe = <A>(
  stream: (speech: Speech.Interface) => Stream.Stream<A>,
  listener: (value: A) => void,
) => {
  const fiber = runtime.runFork(
    use(speech => Stream.runForEach(stream(speech), value => Effect.sync(() => listener(value)))),
  )
  return () => {
    runtime.runFork(Fiber.interrupt(fiber))
  }
}

/** Promise API for host-native speech synthesis and queue playback. */
export const speech = {
  voices: (engine?: string): Promise<ReadonlyArray<Speech.SpeechVoice>> =>
    run(service => service.voices(engine)),
  speak: (input: Speech.SpeakInput): Promise<void> => run(service => service.speak(input)),
  stop: (): Promise<void> => run(service => service.stop),
  queue: {
    play: (input: Speech.QueueInput): Promise<void> => run(service => service.queue.play(input)),
    pause: (): Promise<void> => run(service => service.queue.pause),
    resume: (): Promise<void> => run(service => service.queue.resume),
    stop: (): Promise<void> => run(service => service.queue.stop),
    next: (): Promise<void> => run(service => service.queue.next),
    previous: (): Promise<void> => run(service => service.queue.previous),
    state: (): Promise<Speech.SpeechState> => run(service => service.queue.state),
  },
  onState: (listener: (state: Speech.SpeechState) => void): (() => void) =>
    subscribe(service => service.events.state, listener),
  onFinished: (listener: () => void): (() => void) =>
    subscribe(
      service => service.events.finished,
      () => listener(),
    ),
}
