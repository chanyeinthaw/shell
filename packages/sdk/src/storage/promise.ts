import { Effect, Fiber, ManagedRuntime, Option, Schema, Stream } from 'effect'
import * as Bridge from '../Bridge.ts'
import * as Storage from '../Storage.ts'
import { mutationAccess } from './mutations.ts'
const runtime = ManagedRuntime.make(Storage.live)
const use = <A, E>(f: (database: Storage.Database) => Effect.Effect<A, E>) =>
  Effect.gen(function* () {
    return yield* f((yield* Storage.Storage).database)
  })

/** Lazily delegates a mutation builder to the Effect storage service when a batch is submitted. */
const mutation = (
  build: (bridge: Bridge.Interface) => Storage.MutationSpec,
): Storage.MutationSpec => ({
  wire: Effect.gen(function* () {
    return yield* build(yield* Bridge.Bridge).wire
  }),
})

export const database = {
  collection: <A extends Storage.JsonObject>(name: string, schema: Schema.Codec<A, A>) => ({
    get: (id: string) =>
      runtime.runPromise(
        use(db => db.collection(name, schema).get(id).pipe(Effect.map(Option.getOrNull))),
      ),
    insert: (id: string, value: A, options?: Storage.WriteOptions) =>
      runtime.runPromise(use(db => db.collection(name, schema).insert(id, value, options))),
    update: (id: string, patch: Storage.Patch<A>, options?: Storage.WriteOptions) =>
      runtime.runPromise(use(db => db.collection(name, schema).update(id, patch, options))),
    remove: (id: string, options?: Storage.WriteOptions) =>
      runtime.runPromise(use(db => db.collection(name, schema).remove(id, options))),
    query: (query?: Storage.Query<A>) =>
      runtime.runPromise(use(db => db.collection(name, schema).query(query))),
    watch: (listener: (page: Storage.Page<A>) => void, query?: Storage.Query<A>) => {
      const fiber = runtime.runFork(
        use(db =>
          Stream.runForEach(db.collection(name, schema).watch(query), page =>
            Effect.sync(() => listener(page)),
          ),
        ),
      )
      return () => {
        runtime.runFork(Fiber.interrupt(fiber))
      }
    },
    insertMutation: (id: string, value: A, options?: Storage.WriteOptions) =>
      mutation(bridge => mutationAccess(bridge, name, schema).insertMutation(id, value, options)),
    updateMutation: (id: string, patch: Storage.Patch<A>, options?: Storage.WriteOptions) =>
      mutation(bridge => mutationAccess(bridge, name, schema).updateMutation(id, patch, options)),
    removeMutation: (id: string, options?: Storage.WriteOptions) =>
      mutation(bridge => mutationAccess(bridge, name, schema).removeMutation(id, options)),
  }),
  batch: (mutations: ReadonlyArray<Storage.MutationSpec>) =>
    runtime.runPromise(use(db => db.batch(mutations))),
  sync: () => runtime.runPromise(use(db => db.sync)),
  status: () => runtime.runPromise(use(db => db.status)),
  failures: () => runtime.runPromise(use(db => db.failures)),
  discardFailure: (id: string) => runtime.runPromise(use(db => db.discardFailure(id))),
}
