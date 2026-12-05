import { Context, Effect, Layer, Option, Schema, Stream } from 'effect'
import * as Bridge from './Bridge.ts'
import { ShellError } from './ShellError.ts'
import { decodeReply } from './decodeReply.ts'

export type JsonObject = Bridge.JsonObject
export type Scalar = string | number | boolean | null
type OptionalField<A> = { [K in keyof A]-?: undefined extends A[K] ? K : never }[keyof A] & string

export interface Patch<A> {
  readonly set?: Partial<A>
  readonly unset?: ReadonlyArray<OptionalField<A>>
}
export type Filter<A> = {
  [K in keyof A & string]:
    | {
        readonly field: K
        readonly op: 'eq' | 'ne' | 'gt' | 'gte' | 'lt' | 'lte'
        readonly value: Extract<A[K], Scalar> | null
      }
    | {
        readonly field: K
        readonly op: 'in'
        readonly value: ReadonlyArray<Extract<A[K], Scalar> | null>
      }
}[keyof A & string]
export interface Query<A> {
  readonly where?: ReadonlyArray<Filter<A>>
  readonly orderBy?: { readonly field: keyof A & string; readonly direction: 'asc' | 'desc' }
  readonly search?: { readonly text: string; readonly fields: ReadonlyArray<keyof A & string> }
  readonly limit?: number
  readonly cursor?: string
}
export interface Page<A> {
  readonly documents: ReadonlyArray<{ readonly id: string; readonly value: A }>
  readonly cursor?: string
}
export const Status = Schema.Struct({
  pending: Schema.Natural,
  failed: Schema.Natural,
  syncing: Schema.Boolean,
  error: Schema.optionalKey(Schema.String),
})
export interface Status extends Schema.Schema.Type<typeof Status> {}
const Failure = Schema.Struct({
  mutation: Schema.Struct({
    id: Schema.String,
    collection: Schema.String,
    documentId: Schema.String,
    operation: Schema.Literals(['insert', 'update', 'delete']),
    baseRevision: Schema.Natural,
    value: Schema.optionalKey(Schema.Record(Schema.String, Schema.Json)),
    set: Schema.optionalKey(Schema.Record(Schema.String, Schema.Json)),
    unset: Schema.optionalKey(Schema.Array(Schema.String)),
  }),
  reason: Schema.String,
})
export interface Failure extends Schema.Schema.Type<typeof Failure> {}
export interface Collection<A> {
  readonly get: (id: string) => Effect.Effect<Option.Option<A>, ShellError>
  readonly insert: (id: string, value: A) => Effect.Effect<void, ShellError>
  readonly update: (id: string, patch: Patch<A>) => Effect.Effect<void, ShellError>
  readonly remove: (id: string) => Effect.Effect<void, ShellError>
  readonly query: (query?: Query<A>) => Effect.Effect<Page<A>, ShellError>
  readonly watch: (query?: Query<A>) => Stream.Stream<Page<A>, ShellError>
}
export interface Database {
  readonly collection: <A extends JsonObject>(
    name: string,
    schema: Schema.Codec<A, A>,
  ) => Collection<A>
  readonly sync: Effect.Effect<void, ShellError>
  readonly status: Effect.Effect<Status, ShellError>
  readonly statusChanges: Stream.Stream<Status, ShellError>
  readonly failures: Effect.Effect<ReadonlyArray<Failure>, ShellError>
  readonly discardFailure: (id: string) => Effect.Effect<void, ShellError>
}
export interface Interface {
  readonly database: Database
}
export class Storage extends Context.Service<Storage, Interface>()('@shell/sdk/Storage') {}

const readStatus = decodeReply(Status)
const readFailures = decodeReply(Schema.Array(Failure))
const readCollection = Schema.decodeUnknownOption(Schema.Struct({ collection: Schema.String }))
const schemaFailure = (error: Schema.SchemaError) =>
  new ShellError({ code: 'failed', message: error.message })

export const layer = Layer.effect(
  Storage,
  Effect.gen(function* () {
    const bridge = yield* Bridge.Bridge
    const collection = <A extends JsonObject>(
      name: string,
      schema: Schema.Codec<A, A>,
    ): Collection<A> => {
      const decode = Schema.decodeUnknownEffect(schema)
      const encode = Schema.encodeEffect(schema)
      const read = decodeReply(Schema.NullOr(schema))
      const page = decodeReply(
        Schema.Struct({
          documents: Schema.Array(Schema.Struct({ id: Schema.String, value: schema })),
          cursor: Schema.optionalKey(Schema.String),
        }),
      )
      const get = Effect.fn('Storage.get')(function* (id: string) {
        return Option.fromNullishOr(
          yield* read(bridge.call('storage.get', { collection: name, id })),
        )
      })
      const query = (options: Query<A> = {}) =>
        page(bridge.call('storage.query', { collection: name, ...options }))
      return {
        get,
        insert: Effect.fn('Storage.insert')(function* (id: string, value: A) {
          const encoded = yield* encode(value).pipe(Effect.mapError(schemaFailure))
          yield* bridge.call('storage.insert', { collection: name, id, value: encoded })
        }),
        update: Effect.fn('Storage.update')(function* (id: string, patch: Patch<A>) {
          const current = yield* get(id)
          if (Option.isNone(current))
            return yield* new ShellError({ code: 'failed', message: "Document doesn't exist" })
          const merged = { ...current.value, ...patch.set }
          for (const key of patch.unset ?? []) delete merged[key]
          const valid = yield* decode(merged).pipe(Effect.mapError(schemaFailure))
          const encoded = yield* encode(valid).pipe(Effect.mapError(schemaFailure))
          const set = Object.fromEntries(
            Object.keys(patch.set ?? {}).map(key => [key, encoded[key]]),
          )
          yield* bridge.call('storage.update', { collection: name, id, set, unset: patch.unset })
        }),
        remove: Effect.fn('Storage.remove')(function* (id: string) {
          yield* bridge.call('storage.delete', { collection: name, id })
        }),
        query,
        watch: (options = {}) =>
          Stream.merge(
            Stream.succeed(undefined),
            bridge.events.pipe(
              Stream.filter(
                event =>
                  event.name === 'storage.changed' &&
                  Option.exists(readCollection(event.payload), value => value.collection === name),
              ),
            ),
          ).pipe(Stream.mapEffect(() => query(options))),
      }
    }
    return Storage.of({
      database: {
        collection,
        sync: bridge.call('storage.sync', {}).pipe(Effect.asVoid),
        status: readStatus(bridge.call('storage.status', {})),
        statusChanges: Stream.merge(
          Stream.succeed(undefined),
          bridge.events.pipe(Stream.filter(event => event.name === 'storage.status')),
        ).pipe(Stream.mapEffect(() => readStatus(bridge.call('storage.status', {})))),
        failures: readFailures(bridge.call('storage.failures', {})),
        discardFailure: id => bridge.call('storage.discardFailure', { id }).pipe(Effect.asVoid),
      },
    })
  }),
)
export const live = layer.pipe(Layer.provide(Bridge.layer))
