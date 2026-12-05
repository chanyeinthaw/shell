import { Context, Effect, Layer, Schema, Stream } from 'effect'
import * as Bridge from './Bridge.ts'
import { decodeReply } from './decodeReply.ts'
import { ShellError } from './ShellError.ts'

/** Lifecycle states of the on-device Supertonic model pack. */
export const State = Schema.Literals(['notInstalled', 'downloading', 'installed', 'failed'])
export type State = typeof State.Type

/** Model-pack status and download progress. `progress` is `bytes / totalBytes`. */
export const Status = Schema.Struct({
  state: State,
  progress: Schema.Finite,
  bytes: Schema.Int,
  totalBytes: Schema.Int,
  message: Schema.optionalKey(Schema.String),
})
export interface Status extends Schema.Schema.Type<typeof Status> {}

export interface Interface {
  /** Current model-pack state. */
  readonly status: Effect.Effect<Status, ShellError>
  /** Downloads and verifies the pack. Resolves when installation completes. */
  readonly install: Effect.Effect<void, ShellError>
  /** Cancels the active install; an awaiting install fails `cancelled`. */
  readonly cancel: Effect.Effect<void, ShellError>
  /** Removes the installed pack and staged partial downloads. */
  readonly remove: Effect.Effect<void, ShellError>
  /** Current status, then every `speech.models.progress` event for this app session. */
  readonly progress: Stream.Stream<Status, ShellError>
}

export class SpeechModels extends Context.Service<SpeechModels, Interface>()(
  '@shell/sdk/SpeechModels',
) {}

const readStatus = decodeReply(Status)
const decodeStatus = Schema.decodeUnknownEffect(Status)
const schemaFailure = (error: Schema.SchemaError) =>
  new ShellError({ code: 'failed', message: `Unexpected reply from Shell: ${error.message}` })

export const layer = Layer.effect(
  SpeechModels,
  Effect.gen(function* () {
    const bridge = yield* Bridge.Bridge
    const current = Stream.fromEffect(readStatus(bridge.call('speech.models.status', {})))
    const updates = bridge.events.pipe(
      Stream.filter(event => event.name === 'speech.models.progress'),
      Stream.mapEffect(event => decodeStatus(event.payload).pipe(Effect.mapError(schemaFailure))),
    )

    return SpeechModels.of({
      status: readStatus(bridge.call('speech.models.status', {})),
      install: bridge
        .call('speech.models.install', {})
        .pipe(Effect.asVoid, Effect.withSpan('SpeechModels.install')),
      cancel: bridge
        .call('speech.models.cancel', {})
        .pipe(Effect.asVoid, Effect.withSpan('SpeechModels.cancel')),
      remove: bridge
        .call('speech.models.remove', {})
        .pipe(Effect.asVoid, Effect.withSpan('SpeechModels.remove')),
      progress: Stream.concat(current, updates),
    })
  }),
)

export const live = layer.pipe(Layer.provide(Bridge.layer))
