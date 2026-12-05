import { Context, Effect, Layer, Result, Schema, Stream } from 'effect'
import * as Bridge from './Bridge.ts'
import { ShellError, ShellErrorCode } from './ShellError.ts'
import { decodeReply } from './decodeReply.ts'

/** Speech rate as a multiple of normal speed. */
export const Rate = Schema.Finite.check(Schema.isBetween({ minimum: 0.5, maximum: 2 }))

/** A voice exposed by one synthesis engine. */
export const SpeechVoice = Schema.Struct({
  id: Schema.String,
  name: Schema.String,
  language: Schema.String,
  engine: Schema.String,
  quality: Schema.optionalKey(Schema.String),
})
export interface SpeechVoice extends Schema.Schema.Type<typeof SpeechVoice> {}

/** One utterance. `voice` is an engine-specific voice ID; `engine` defaults to "apple". */
export const SpeakInput = Schema.Struct({
  text: Schema.NonEmptyString,
  language: Schema.NonEmptyString,
  voice: Schema.optionalKey(Schema.String),
  engine: Schema.optionalKey(Schema.NonEmptyString),
  rate: Schema.optionalKey(Rate),
})
export interface SpeakInput extends Schema.Schema.Type<typeof SpeakInput> {}

/** One native queue item. Playback continues without JavaScript between items. */
export const QueueItem = Schema.Struct({
  id: Schema.NonEmptyString,
  text: Schema.NonEmptyString,
  language: Schema.NonEmptyString,
  voice: Schema.optionalKey(Schema.String),
  engine: Schema.NonEmptyString,
  rate: Rate,
})
export interface QueueItem extends Schema.Schema.Type<typeof QueueItem> {}

export const QueueOptions = Schema.Struct({
  /** Seconds inserted by the host between items. */
  delayBetweenItems: Schema.optionalKey(
    Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 86_400 })),
  ),
  startIndex: Schema.optionalKey(Schema.Natural),
  loop: Schema.optionalKey(Schema.Boolean),
  /** Starts a host Live Activity that is updated natively as items advance. */
  activity: Schema.optionalKey(Schema.Struct({ title: Schema.NonEmptyString })),
})
export interface QueueOptions extends Schema.Schema.Type<typeof QueueOptions> {}

export const QueueInput = Schema.Struct({
  items: Schema.Array(QueueItem).check(Schema.isMinLength(1)),
  options: Schema.optionalKey(QueueOptions),
})
export interface QueueInput extends Schema.Schema.Type<typeof QueueInput> {}

export const SpeechStateName = Schema.Literals(['idle', 'playing', 'paused'])
export type SpeechStateName = typeof SpeechStateName.Type

/** A playback failure in the same shape as bridge errors. */
export const SpeechStateError = Schema.Struct({
  code: ShellErrorCode,
  message: Schema.String,
})
export interface SpeechStateError extends Schema.Schema.Type<typeof SpeechStateError> {}

/** Current queue position. `index` and `itemId` are null while idle. */
export const SpeechState = Schema.Struct({
  state: SpeechStateName,
  index: Schema.NullOr(Schema.Int),
  itemId: Schema.NullOr(Schema.String),
  /** Present when an item failed and the queue paused. */
  error: Schema.optionalKey(SpeechStateError),
})
export interface SpeechState extends Schema.Schema.Type<typeof SpeechState> {}

/** Host-native speech synthesis and queue playback. */
export interface Interface {
  /** Voices from all available engines, or from one engine when its ID is passed. */
  readonly voices: (engine?: string) => Effect.Effect<ReadonlyArray<SpeechVoice>, ShellError>
  /** Speaks one utterance and completes when playback finishes. Replaces any current speech playback. */
  readonly speak: (input: SpeakInput) => Effect.Effect<void, ShellError>
  /** Stops any current speech playback. */
  readonly stop: Effect.Effect<void, ShellError>
  readonly queue: {
    /** Starts a native queue, replacing any current speech playback. Returns immediately. */
    readonly play: (input: QueueInput) => Effect.Effect<void, ShellError>
    readonly pause: Effect.Effect<void, ShellError>
    readonly resume: Effect.Effect<void, ShellError>
    readonly stop: Effect.Effect<void, ShellError>
    readonly next: Effect.Effect<void, ShellError>
    readonly previous: Effect.Effect<void, ShellError>
    readonly state: Effect.Effect<SpeechState, ShellError>
  }
  readonly events: {
    readonly state: Stream.Stream<SpeechState>
    /** Emitted when a queue completes, including when next skips past its final item. */
    readonly finished: Stream.Stream<void>
  }
}
export class Speech extends Context.Service<Speech, Interface>()('@shell/sdk/Speech') {}

const schemaFailure = (error: Schema.SchemaError) =>
  new ShellError({ code: 'failed', message: error.message })
const encodeSpeakInput = Schema.encodeEffect(SpeakInput)
const encodeQueueInput = Schema.encodeEffect(QueueInput)
const readVoices = decodeReply(Schema.Array(SpeechVoice))
const readState = decodeReply(SpeechState)
const decodeStateEvent = Schema.decodeUnknownOption(SpeechState)

export const layer = Layer.effect(
  Speech,
  Effect.gen(function* () {
    const bridge = yield* Bridge.Bridge

    return Speech.of({
      voices: engine => readVoices(bridge.call('speech.voices', { engine })),
      speak: Effect.fn('Speech.speak')(function* (input: SpeakInput) {
        const encoded = yield* encodeSpeakInput(input).pipe(Effect.mapError(schemaFailure))
        yield* bridge.call('speech.speak', encoded)
      }),
      stop: bridge.call('speech.stop', {}).pipe(Effect.asVoid),
      queue: {
        play: Effect.fn('Speech.queue.play')(function* (input: QueueInput) {
          const encoded = yield* encodeQueueInput(input).pipe(Effect.mapError(schemaFailure))
          yield* bridge.call('speech.queue.play', encoded)
        }),
        pause: bridge.call('speech.queue.pause', {}).pipe(Effect.asVoid),
        resume: bridge.call('speech.queue.resume', {}).pipe(Effect.asVoid),
        stop: bridge.call('speech.queue.stop', {}).pipe(Effect.asVoid),
        next: bridge.call('speech.queue.next', {}).pipe(Effect.asVoid),
        previous: bridge.call('speech.queue.previous', {}).pipe(Effect.asVoid),
        state: readState(bridge.call('speech.queue.state', {})),
      },
      events: {
        state: bridge.events.pipe(
          Stream.filter(event => event.name === 'speech.state'),
          Stream.filterMap(event =>
            Result.fromOption(decodeStateEvent(event.payload), () => event.name),
          ),
        ),
        finished: bridge.events.pipe(
          Stream.filter(event => event.name === 'speech.finished'),
          Stream.map(() => undefined),
        ),
      },
    })
  }),
)
export const live = layer.pipe(Layer.provide(Bridge.layer))
