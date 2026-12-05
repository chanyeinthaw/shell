import type { D1Client } from '@effect/sql-d1/D1Client'
import { Context, Effect, Schema } from 'effect'
import { uuid } from './Crypto.ts'
import { badRequest } from './errors.ts'

const Name = Schema.String.check(Schema.isPattern(/^[A-Za-z_][A-Za-z0-9_]{0,63}$/))
const Key = Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(256))
const ObjectValue = Schema.Record(Schema.String, Schema.Json)
const Mutation = Schema.Struct({
  id: Schema.String.check(Schema.isPattern(/^[A-Fa-f0-9-]{36}$/)),
  collection: Name,
  documentId: Key,
  operation: Schema.Literals(['insert', 'update', 'delete']),
  baseRevision: Schema.Natural,
  value: Schema.optionalKey(ObjectValue),
  set: Schema.optionalKey(Schema.Record(Name, Schema.Json)),
  unset: Schema.optionalKey(Schema.Array(Name).check(Schema.isMaxLength(64))),
})
export const Input = Schema.Struct({
  cursor: Schema.Natural,
  mutations: Schema.Array(Mutation).check(Schema.isMaxLength(10)),
})
export interface Input extends Schema.Schema.Type<typeof Input> {}

const Receipt = Schema.Struct({
  id: Schema.String,
  status: Schema.String,
  stale: Schema.Int,
  seq: Schema.NullOr(Schema.Int),
})
const Change = Schema.Struct({
  seq: Schema.Int,
  collection: Schema.String,
  id: Schema.String,
  data: Schema.NullOr(Schema.String),
  revision: Schema.Int,
  deleted: Schema.Int,
})
const decodeReceipts = Schema.decodeUnknownEffect(Schema.Array(Receipt))
const decodeChanges = Schema.decodeUnknownEffect(Schema.Array(Change))
const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Json))
const encodeObject = Schema.encodeEffect(Schema.fromJsonString(ObjectValue))
const decodeObject = Schema.decodeUnknownEffect(Schema.fromJsonString(ObjectValue))

export class Sync extends Context.Service<
  Sync,
  {
    readonly exchange: ReturnType<typeof make>['exchange']
  }
>()('@shell/backend/Sync') {}

/** Each mutation, its retry receipt, and the change-log snapshot commit in one D1 batch. */
export const make = (sql: D1Client) => {
  const exchange = Effect.fn('Sync.exchange')(function* (
    userId: string,
    appId: string,
    input: Input,
  ) {
    if (
      input.mutations.some(
        mutation =>
          (mutation.operation === 'insert' && mutation.value === undefined) ||
          Object.keys(mutation.set ?? {}).length > 64,
      )
    )
      return yield* badRequest('Insert requires an object; updates may change at most 64 fields')
    const acks: Array<typeof Receipt.Type> = []
    for (const mutation of input.mutations) {
      const attempt = yield* uuid
      const scope = sql`user_id = ${userId} AND app_id = ${appId}`
      const document = sql`${scope} AND collection = ${mutation.collection} AND id = ${mutation.documentId}`
      let patched = sql`COALESCE((SELECT data FROM sync_documents WHERE ${document}), '{}')`
      for (const [field, value] of Object.entries(mutation.set ?? {})) {
        patched = sql`json_set(${patched}, ${`$.${field}`}, json(${yield* encodeJson(value).pipe(Effect.orDie)}))`
      }
      for (const field of mutation.unset ?? [])
        patched = sql`json_remove(${patched}, ${`$.${field}`})`
      const value = yield* encodeObject(mutation.value ?? {}).pipe(Effect.orDie)
      const apply = sql`EXISTS (SELECT 1 FROM sync_receipts WHERE ${scope} AND id = ${mutation.id} AND attempt = ${attempt} AND status = 'accepted')`
      const first = sql`INSERT OR IGNORE INTO sync_receipts(user_id, app_id, id, attempt, status, stale)
        SELECT ${userId}, ${appId}, ${mutation.id}, ${attempt},
          CASE
            WHEN ${mutation.operation} = 'insert' AND EXISTS (SELECT 1 FROM sync_documents WHERE ${document}) THEN 'exists'
            WHEN ${mutation.operation} = 'update' AND NOT EXISTS (SELECT 1 FROM sync_documents WHERE ${document} AND deleted = 0) THEN 'missing_or_deleted'
            WHEN ${mutation.operation} = 'insert' AND length(CAST(${value} AS BLOB)) > 16384 THEN 'too_large'
            WHEN ${mutation.operation} = 'update' AND length(CAST(${patched} AS BLOB)) > 16384 THEN 'too_large'
            ELSE 'accepted'
          END,
          CASE WHEN COALESCE((SELECT revision FROM sync_documents WHERE ${document}), 0) != ${mutation.baseRevision} THEN 1 ELSE 0 END`
      const write =
        mutation.operation === 'update'
          ? sql`UPDATE sync_documents SET data = ${patched}, revision = revision + 1 WHERE ${document} AND ${apply}`
          : mutation.operation === 'insert'
            ? sql`INSERT INTO sync_documents(user_id, app_id, collection, id, data, revision, deleted)
              SELECT ${userId}, ${appId}, ${mutation.collection}, ${mutation.documentId}, ${value}, 1, 0 WHERE ${apply}`
            : sql`INSERT INTO sync_documents(user_id, app_id, collection, id, data, revision, deleted)
              SELECT ${userId}, ${appId}, ${mutation.collection}, ${mutation.documentId}, NULL, 1, 1 WHERE ${apply}
              ON CONFLICT(user_id, app_id, collection, id) DO UPDATE SET data = NULL, deleted = 1, revision = revision + 1`
      yield* sql
        .batch([
          first,
          write,
          sql`INSERT INTO sync_changes(user_id, app_id, mutation_id, collection, id, data, revision, deleted)
          SELECT user_id, app_id, ${mutation.id}, collection, id, data, revision, deleted FROM sync_documents
          WHERE ${document} AND ${apply}`,
        ])
        .pipe(Effect.orDie)
      const receipts = yield* sql`SELECT r.id, r.status, r.stale, c.seq FROM sync_receipts r
        LEFT JOIN sync_changes c ON c.user_id = r.user_id AND c.app_id = r.app_id AND c.mutation_id = r.id
        WHERE r.user_id = ${userId} AND r.app_id = ${appId} AND r.id = ${mutation.id}`.pipe(
        Effect.flatMap(decodeReceipts),
        Effect.orDie,
      )
      acks.push(...receipts)
    }
    const rows = yield* sql`SELECT seq, collection, id, data, revision, deleted FROM sync_changes
      WHERE user_id = ${userId} AND app_id = ${appId} AND seq > ${input.cursor} ORDER BY seq LIMIT 65`.pipe(
      Effect.flatMap(decodeChanges),
      Effect.orDie,
    )
    const changes = yield* Effect.forEach(rows.slice(0, 64), row =>
      Effect.gen(function* () {
        return {
          ...row,
          deleted: row.deleted === 1,
          data: row.data === null ? null : yield* decodeObject(row.data).pipe(Effect.orDie),
        }
      }),
    )
    return { acks, changes, cursor: changes.at(-1)?.seq ?? input.cursor, hasMore: rows.length > 64 }
  })
  return { exchange }
}
