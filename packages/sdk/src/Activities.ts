import { Context, Effect, Layer, Schema } from 'effect'
import * as Bridge from './Bridge.ts'
import { ShellError } from './ShellError.ts'
import { decodeReply } from './decodeReply.ts'

/** Playback glyph shown by the host template. */
export const ActivityStatus = Schema.Literals(['playing', 'paused'])
export type ActivityStatus = typeof ActivityStatus.Type

/** Content for Shell's host-owned general Live Activity template. */
export const ActivityContent = Schema.Struct({
  title: Schema.String,
  subtitle: Schema.optionalKey(Schema.String),
  /** Fraction complete, from 0 to 1. */
  progress: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))),
  status: Schema.optionalKey(ActivityStatus),
  /** Countdown target, encoded as epoch milliseconds on the bridge. */
  deadline: Schema.optionalKey(Schema.DateFromMillis),
})
export interface ActivityContent extends Schema.Schema.Type<typeof ActivityContent> {}

/** Live Activities owned by the current mini app. */
export interface Interface {
  /** Starts an activity and returns its Shell-owned ID. */
  readonly start: (content: ActivityContent) => Effect.Effect<string, ShellError>
  readonly update: (id: string, content: ActivityContent) => Effect.Effect<void, ShellError>
  readonly end: (id: string) => Effect.Effect<void, ShellError>
  /** IDs of this app's active activities. */
  readonly list: Effect.Effect<ReadonlyArray<string>, ShellError>
}
export class Activities extends Context.Service<Activities, Interface>()('@shell/sdk/Activities') {}

const schemaFailure = (error: Schema.SchemaError) =>
  new ShellError({ code: 'failed', message: error.message })
const encodeContent = Schema.encodeEffect(ActivityContent)
const readID = decodeReply(Schema.String)
const readIDs = decodeReply(Schema.Array(Schema.String))

export const layer = Layer.effect(
  Activities,
  Effect.gen(function* () {
    const bridge = yield* Bridge.Bridge
    const encode = Effect.fnUntraced(function* (content: ActivityContent) {
      return yield* encodeContent(content).pipe(Effect.mapError(schemaFailure))
    })
    return Activities.of({
      start: Effect.fn('Activities.start')(function* (content: ActivityContent) {
        return yield* readID(bridge.call('activities.start', { content: yield* encode(content) }))
      }),
      update: Effect.fn('Activities.update')(function* (id: string, content: ActivityContent) {
        yield* bridge.call('activities.update', { id, content: yield* encode(content) })
      }),
      end: Effect.fn('Activities.end')(function* (id: string) {
        yield* bridge.call('activities.end', { id })
      }),
      list: readIDs(bridge.call('activities.list', {})),
    })
  }),
)
export const live = layer.pipe(Layer.provide(Bridge.layer))
