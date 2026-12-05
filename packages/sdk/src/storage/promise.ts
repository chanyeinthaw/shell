import { Effect, Fiber, ManagedRuntime, Option, Schema, Stream } from 'effect'
import * as Storage from '../Storage.ts'
const runtime = ManagedRuntime.make(Storage.live)
const use = <A, E>(f: (database: Storage.Database) => Effect.Effect<A, E>) =>
  Effect.gen(function* () {
    return yield* f((yield* Storage.Storage).database)
  })
export const database = {
  collection: <A extends Storage.JsonObject>(name: string, schema: Schema.Codec<A, A>) => ({
    get: (id: string) =>
      runtime.runPromise(
        use(db => db.collection(name, schema).get(id).pipe(Effect.map(Option.getOrNull))),
      ),
    insert: (id: string, value: A) =>
      runtime.runPromise(use(db => db.collection(name, schema).insert(id, value))),
    update: (id: string, patch: Storage.Patch<A>) =>
      runtime.runPromise(use(db => db.collection(name, schema).update(id, patch))),
    remove: (id: string) => runtime.runPromise(use(db => db.collection(name, schema).remove(id))),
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
  }),
  sync: () => runtime.runPromise(use(db => db.sync)),
  status: () => runtime.runPromise(use(db => db.status)),
  failures: () => runtime.runPromise(use(db => db.failures)),
  discardFailure: (id: string) => runtime.runPromise(use(db => db.discardFailure(id))),
}
