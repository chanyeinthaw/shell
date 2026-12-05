import { Context, Effect, Layer, Option, Schema, Stream } from 'effect'
import * as Bridge from './Bridge.ts'
import { ShellError } from './ShellError.ts'
import { decodeReply } from './decodeReply.ts'
import { MutationState, mutationAccess } from './storage/mutations.ts'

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
/** A document and its confirmed server revision. Pass that revision back as `expectedRevision` for checked writes. */
export interface Entry<A> {
  readonly id: string
  readonly value: A
  readonly revision: number
}
export interface Page<A> {
  readonly documents: ReadonlyArray<Entry<A>>
  readonly cursor?: string
}
export interface WriteOptions {
  readonly expectedRevision?: number
}

/** A schema-validated mutation description for `Database.batch`. The wire effect is evaluated when the batch is submitted. */
export interface MutationSpec {
  readonly wire: Effect.Effect<JsonObject, ShellError, Bridge.Bridge | MutationState>
}

export const Status = Schema.Struct({
  pending: Schema.Natural,
  failed: Schema.Natural,
  syncing: Schema.Boolean,
  error: Schema.optionalKey(Schema.String),
})
export interface Status extends Schema.Schema.Type<typeof Status> {}

export const FailureReason = Schema.Literals([
  'revision_conflict',
  'exists',
  'missing_or_deleted',
  'too_large',
])
export type FailureReason = typeof FailureReason.Type
/** Which ordered mutation rejected its batch, with the server revision that made the check fail. */
export const Conflict = Schema.Struct({
  collection: Schema.String,
  documentId: Schema.String,
  reason: FailureReason,
  expectedRevision: Schema.optionalKey(Schema.Natural),
  actualRevision: Schema.Natural,
  deleted: Schema.Boolean,
})
export interface Conflict extends Schema.Schema.Type<typeof Conflict> {}

const WireMutation = Schema.Struct({
  collection: Schema.String,
  documentId: Schema.String,
  operation: Schema.Literals(['insert', 'update', 'delete']),
  baseRevision: Schema.Natural,
  expectedRevision: Schema.optionalKey(Schema.Natural),
  value: Schema.optionalKey(Schema.Record(Schema.String, Schema.Json)),
  set: Schema.optionalKey(Schema.Record(Schema.String, Schema.Json)),
  unset: Schema.optionalKey(Schema.Array(Schema.String)),
})
const Failure = Schema.Struct({
  batch: Schema.Struct({
    id: Schema.String,
    mutations: Schema.Array(WireMutation),
  }),
  reason: FailureReason,
  conflict: Schema.optionalKey(Conflict),
})
export interface Failure extends Schema.Schema.Type<typeof Failure> {}

export interface Collection<A> {
  readonly get: (id: string) => Effect.Effect<Option.Option<Entry<A>>, ShellError>
  readonly insert: (id: string, value: A, options?: WriteOptions) => Effect.Effect<void, ShellError>
  readonly update: (
    id: string,
    patch: Patch<A>,
    options?: WriteOptions,
  ) => Effect.Effect<void, ShellError>
  readonly remove: (id: string, options?: WriteOptions) => Effect.Effect<void, ShellError>
  readonly query: (query?: Query<A>) => Effect.Effect<Page<A>, ShellError>
  readonly watch: (query?: Query<A>) => Stream.Stream<Page<A>, ShellError>
  readonly insertMutation: (id: string, value: A, options?: WriteOptions) => MutationSpec
  readonly updateMutation: (id: string, patch: Patch<A>, options?: WriteOptions) => MutationSpec
  readonly removeMutation: (id: string, options?: WriteOptions) => MutationSpec
}
export interface Database {
  readonly collection: <A extends JsonObject>(
    name: string,
    schema: Schema.Codec<A, A>,
  ) => Collection<A>
  readonly batch: (mutations: ReadonlyArray<MutationSpec>) => Effect.Effect<void, ShellError>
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
const mutationKey = (collection: string, id: string) => `${collection}|${id}`
export const layer = Layer.effect(
  Storage,
  Effect.gen(function* () {
    const bridge = yield* Bridge.Bridge

    const batch = Effect.fn('Storage.batch')(function* (mutations: ReadonlyArray<MutationSpec>) {
      if (mutations.length < 1 || mutations.length > 10) {
        return yield* new ShellError({
          code: 'failed',
          message: 'A batch requires 1–10 mutations',
        })
      }
      const snapshots = new Map<string, JsonObject | null>()
      const mutationState: MutationState['Service'] = {
        get: (collection, id) => {
          const stateKey = mutationKey(collection, id)
          if (!snapshots.has(stateKey)) return bridge.call('storage.get', { collection, id })
          const value = snapshots.get(stateKey) ?? null
          return Effect.succeed(value === null ? null : { id, value, revision: 0 })
        },
        set: (collection, id, value) =>
          Effect.sync(() => {
            snapshots.set(mutationKey(collection, id), value)
          }),
      }
      const wire: Array<JsonObject> = []
      for (const mutation of mutations) {
        wire.push(
          yield* mutation.wire.pipe(
            Effect.provideService(MutationState, mutationState),
            Effect.provideService(Bridge.Bridge, bridge),
          ),
        )
      }
      yield* bridge.call('storage.batch', { mutations: wire })
    })

    const collection = <A extends JsonObject>(
      name: string,
      schema: Schema.Codec<A, A>,
    ): Collection<A> => {
      const { get, insertMutation, updateMutation, removeMutation } = mutationAccess(
        bridge,
        name,
        schema,
      )
      const entry = Schema.Struct({ id: Schema.String, value: schema, revision: Schema.Natural })
      const page = decodeReply(
        Schema.Struct({
          documents: Schema.Array(entry),
          cursor: Schema.optionalKey(Schema.String),
        }),
      )
      const query = (options: Query<A> = {}) =>
        page(bridge.call('storage.query', { collection: name, ...options }))
      return {
        get,
        insert: (id, value, options) => batch([insertMutation(id, value, options)]),
        update: (id, patch, options) => batch([updateMutation(id, patch, options)]),
        remove: (id, options) => batch([removeMutation(id, options)]),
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
        insertMutation,
        updateMutation,
        removeMutation,
      }
    }
    return Storage.of({
      database: {
        collection,
        batch,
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
