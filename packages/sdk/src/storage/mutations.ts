import { Context, Effect, Option, Schema } from 'effect'
import type * as Bridge from '../Bridge.ts'
import { ShellError } from '../ShellError.ts'
import { decodeReply } from '../decodeReply.ts'
import type { MutationSpec, Patch, WriteOptions } from '../Storage.ts'

const schemaFailure = (error: Schema.SchemaError) =>
  new ShellError({ code: 'failed', message: error.message })

const revision = (options: WriteOptions | undefined) => {
  if (options?.expectedRevision === undefined) return {}
  return { expectedRevision: options.expectedRevision }
}

interface MutationStateService {
  readonly get: (collection: string, id: string) => Effect.Effect<Bridge.Json, ShellError>
  readonly set: (
    collection: string,
    id: string,
    value: Bridge.JsonObject | null,
  ) => Effect.Effect<void>
}

/** Batch-scoped document contents used to validate ordered mutations against each other. */
export class MutationState extends Context.Service<MutationState, MutationStateService>()(
  '@shell/sdk/storage/mutations/MutationState',
) {}

/** Schema-validated mutation builders shared by the Effect and Promise APIs. */
export const mutationAccess = <A extends Bridge.JsonObject>(
  bridge: Bridge.Interface,
  name: string,
  schema: Schema.Codec<A, A>,
) => {
  const decode = Schema.decodeUnknownEffect(schema)
  const encode = Schema.encodeEffect(schema)
  const entry = Schema.Struct({ id: Schema.String, value: schema, revision: Schema.Natural })
  const read = decodeReply(Schema.NullOr(entry))
  const get = Effect.fn('Storage.get')(function* (id: string) {
    return Option.fromNullishOr(yield* read(bridge.call('storage.get', { collection: name, id })))
  })
  const encodePatch = Effect.fn('Storage.encodePatch')(function* (id: string, patch: Patch<A>) {
    const state = yield* MutationState
    const current = Option.fromNullishOr(yield* read(state.get(name, id)))
    if (Option.isNone(current))
      return yield* new ShellError({ code: 'failed', message: "Document doesn't exist" })
    const merged = { ...current.value.value, ...patch.set }
    for (const key of patch.unset ?? []) delete merged[key]
    const valid = yield* decode(merged).pipe(Effect.mapError(schemaFailure))
    const encoded = yield* encode(valid).pipe(Effect.mapError(schemaFailure))
    yield* state.set(name, id, encoded)
    const set = Object.fromEntries(Object.keys(patch.set ?? {}).map(key => [key, encoded[key]]))
    if (patch.unset === undefined) return { set }
    return { set, unset: patch.unset }
  })
  const insertMutation = (id: string, value: A, options?: WriteOptions): MutationSpec => ({
    wire: Effect.gen(function* () {
      const encoded = yield* encode(value).pipe(Effect.mapError(schemaFailure))
      const state = yield* MutationState
      yield* state.set(name, id, encoded)
      return {
        collection: name,
        id,
        operation: 'insert',
        value: encoded,
        ...revision(options),
      }
    }),
  })
  const updateMutation = (id: string, patch: Patch<A>, options?: WriteOptions): MutationSpec => ({
    wire: Effect.gen(function* () {
      const encoded = yield* encodePatch(id, patch)
      return {
        collection: name,
        id,
        operation: 'update',
        ...encoded,
        ...revision(options),
      }
    }),
  })
  const removeMutation = (id: string, options?: WriteOptions): MutationSpec => ({
    wire: Effect.gen(function* () {
      const state = yield* MutationState
      yield* state.set(name, id, null)
      return {
        collection: name,
        id,
        operation: 'delete',
        ...revision(options),
      }
    }),
  })
  return { get, insertMutation, updateMutation, removeMutation }
}
