import type { D1Client } from '@effect/sql-d1/D1Client'
import { Context, Effect, Result, Schema } from 'effect'
import type { Fragment, Statement } from 'effect/sql/Statement'
import { uuid } from './Crypto.ts'
import { badRequest } from './errors.ts'

const Name = Schema.String.check(Schema.isPattern(/^[A-Za-z_][A-Za-z0-9_]{0,63}$/))
const Key = Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(256))
const ObjectValue = Schema.Record(Schema.String, Schema.Json)
type ObjectValue = typeof ObjectValue.Type
const Mutation = Schema.Struct({
  collection: Name,
  documentId: Key,
  operation: Schema.Literals(['insert', 'update', 'delete']),
  baseRevision: Schema.Natural,
  expectedRevision: Schema.optionalKey(Schema.Natural),
  value: Schema.optionalKey(ObjectValue),
  set: Schema.optionalKey(Schema.Record(Name, Schema.Json)),
  unset: Schema.optionalKey(Schema.Array(Name).check(Schema.isMaxLength(64))),
})
export type Mutation = typeof Mutation.Type
const Batch = Schema.Struct({
  id: Schema.String.check(Schema.isPattern(/^[A-Fa-f0-9-]{36}$/)),
  mutations: Schema.Array(Mutation).check(Schema.isMinLength(1), Schema.isMaxLength(10)),
})
export type Batch = typeof Batch.Type
export const Input = Schema.Struct({
  cursor: Schema.Natural,
  batches: Schema.Array(Batch).check(Schema.isMaxLength(10)),
})
export interface Input extends Schema.Schema.Type<typeof Input> {}

const Conflict = Schema.Struct({
  collection: Schema.String,
  documentId: Schema.String,
  reason: Schema.String,
  expectedRevision: Schema.optionalKey(Schema.Natural),
  actualRevision: Schema.Natural,
  deleted: Schema.Boolean,
})
export interface Conflict extends Schema.Schema.Type<typeof Conflict> {}

const Receipt = Schema.Struct({
  id: Schema.String,
  status: Schema.String,
  stale: Schema.Int,
  seq: Schema.NullOr(Schema.Int),
  conflict: Schema.NullOr(Schema.String),
})
const StoredDocument = Schema.Struct({
  collection: Schema.String,
  id: Schema.String,
  data: Schema.NullOr(ObjectValue),
  revision: Schema.Int,
  deleted: Schema.Int,
})
const ChangeRow = Schema.Struct({
  seq: Schema.Int,
  batch_id: Schema.String,
  documents: Schema.fromJsonString(Schema.Array(StoredDocument)),
})
const StateRow = Schema.Struct({
  collection: Schema.String,
  id: Schema.String,
  revision: Schema.Int,
  deleted: Schema.Int,
  data: Schema.NullOr(Schema.fromJsonString(ObjectValue)),
})
type StateRow = typeof StateRow.Type

const decodeReceipts = Schema.decodeUnknownEffect(Schema.Array(Receipt))
const decodeChangeRows = Schema.decodeUnknownEffect(Schema.Array(ChangeRow))
const decodeStates = Schema.decodeUnknownEffect(Schema.Array(StateRow))
const decodeConflict = Schema.decodeUnknownEffect(Schema.fromJsonString(Conflict))
const encodeConflict = Schema.encodeEffect(Schema.fromJsonString(Conflict))
const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Json))
const encodeObject = Schema.encodeEffect(Schema.fromJsonString(ObjectValue))

export class Sync extends Context.Service<
  Sync,
  {
    readonly exchange: ReturnType<typeof make>['exchange']
  }
>()('@shell/backend/Sync') {}

interface Ack {
  readonly id: string
  readonly status: string
  readonly stale: number
  readonly seq: number | null
  readonly conflict?: Conflict
}

interface ValidationFailure {
  readonly status: 'revision_conflict' | 'exists' | 'missing_or_deleted' | 'too_large'
  readonly conflict: Conflict
}

interface SimulatedDocument {
  readonly revision: number
  readonly deleted: boolean
  readonly exists: boolean
  readonly data: ObjectValue | null
}

const documentKey = (collection: string, id: string) => `${collection}\u0000${id}`
const utf8Length = (value: string) => new TextEncoder().encode(value).length

type StepResult = { readonly failure: ValidationFailure } | { readonly document: SimulatedDocument }

const withExpectedRevision = (
  mutation: Mutation,
  detail: {
    collection: string
    documentId: string
    reason: ValidationFailure['status']
    actualRevision: number
    deleted: boolean
  },
) => {
  if (mutation.expectedRevision === undefined) return detail
  return { ...detail, expectedRevision: mutation.expectedRevision }
}

const conflictFor = (
  mutation: Mutation,
  state: SimulatedDocument,
  reason: ValidationFailure['status'],
): ValidationFailure => ({
  status: reason,
  conflict: withExpectedRevision(mutation, {
    collection: mutation.collection,
    documentId: mutation.documentId,
    reason,
    actualRevision: state.revision,
    deleted: state.deleted,
  }),
})

const tooLarge = (data: ObjectValue) => utf8Length(JSON.stringify(data)) > 16384

const insertStep = (mutation: Mutation, state: SimulatedDocument): StepResult => {
  if (state.exists) return { failure: conflictFor(mutation, state, 'exists') }
  const data = mutation.value ?? {}
  if (tooLarge(data)) return { failure: conflictFor(mutation, state, 'too_large') }
  return { document: { revision: 1, deleted: false, exists: true, data } }
}

const updateStep = (mutation: Mutation, state: SimulatedDocument): StepResult => {
  if (!state.exists || state.deleted || state.data === null) {
    return { failure: conflictFor(mutation, state, 'missing_or_deleted') }
  }
  const data = { ...state.data }
  for (const [field, value] of Object.entries(mutation.set ?? {})) data[field] = value
  for (const field of mutation.unset ?? []) delete data[field]
  if (tooLarge(data)) return { failure: conflictFor(mutation, state, 'too_large') }
  return { document: { ...state, revision: state.revision + 1, data } }
}

const deleteStep = (state: SimulatedDocument): StepResult => ({
  document: {
    revision: state.exists ? state.revision + 1 : 1,
    deleted: true,
    exists: true,
    data: null,
  },
})

const initialState = (rows: ReadonlyArray<StateRow>, mutation: Mutation): SimulatedDocument => {
  const stored = rows.find(
    candidate =>
      candidate.collection === mutation.collection && candidate.id === mutation.documentId,
  )
  return {
    revision: stored?.revision ?? 0,
    deleted: stored?.deleted === 1,
    exists: stored !== undefined,
    data: stored?.data ?? null,
  }
}

const mutationStep = (mutation: Mutation, state: SimulatedDocument): StepResult => {
  switch (mutation.operation) {
    case 'insert':
      return insertStep(mutation, state)
    case 'update':
      return updateStep(mutation, state)
    case 'delete':
      return deleteStep(state)
  }
}

/** Validates ordered mutations against one simulated snapshot, including mutations earlier in the batch. */
const validateBatch = (batch: Batch, rows: ReadonlyArray<StateRow>): ValidationFailure | null => {
  const states = new Map<string, SimulatedDocument>()
  for (const mutation of batch.mutations) {
    const key = documentKey(mutation.collection, mutation.documentId)
    const state = states.get(key) ?? initialState(rows, mutation)
    states.set(key, state)
    if (mutation.expectedRevision !== undefined && mutation.expectedRevision !== state.revision) {
      return conflictFor(mutation, state, 'revision_conflict')
    }
    const result = mutationStep(mutation, state)
    if ('failure' in result) return result.failure
    states.set(key, result.document)
  }
  return null
}

/** Each batch, its retry receipt, and its one change-log row commit in one atomic D1 batch. */
export const make = (sql: D1Client) => {
  const loadReceipt = Effect.fnUntraced(function* (userId: string, appId: string, batchId: string) {
    const rows = yield* sql`SELECT r.id, r.status, r.stale, c.seq, r.conflict FROM sync_receipts r
      LEFT JOIN sync_changes c ON c.user_id = r.user_id AND c.app_id = r.app_id AND c.batch_id = r.id
      WHERE r.user_id = ${userId} AND r.app_id = ${appId} AND r.id = ${batchId}`.pipe(
      Effect.flatMap(decodeReceipts),
      Effect.orDie,
    )
    return rows[0]
  })

  const ackFromReceipt = Effect.fnUntraced(function* (receipt: typeof Receipt.Type) {
    const base = {
      id: receipt.id,
      status: receipt.status,
      stale: receipt.stale,
      seq: receipt.seq,
    }
    if (receipt.conflict === null) return base
    return {
      ...base,
      conflict: yield* decodeConflict(receipt.conflict).pipe(Effect.orDie),
    }
  })

  const keyCondition = (mutations: ReadonlyArray<Mutation>): Fragment => {
    const keys = new Map<string, Mutation>()
    for (const mutation of mutations) {
      keys.set(documentKey(mutation.collection, mutation.documentId), mutation)
    }
    return sql.or(
      [...keys.values()].map(
        mutation => sql`(collection = ${mutation.collection} AND id = ${mutation.documentId})`,
      ),
    )
  }

  const loadStates = Effect.fnUntraced(function* (
    userId: string,
    appId: string,
    mutations: ReadonlyArray<Mutation>,
  ) {
    return yield* sql`SELECT collection, id, revision, deleted, data FROM sync_documents
      WHERE user_id = ${userId} AND app_id = ${appId} AND (${keyCondition(mutations)})`.pipe(
      Effect.flatMap(decodeStates),
      Effect.orDie,
    )
  })

  const recordFailure = Effect.fnUntraced(function* (
    userId: string,
    appId: string,
    batch: Batch,
    failure: ValidationFailure,
  ) {
    const conflict = yield* encodeConflict(failure.conflict).pipe(Effect.orDie)
    yield* sql`INSERT OR IGNORE INTO sync_receipts(user_id, app_id, id, attempt, status, stale, conflict)
      VALUES (${userId}, ${appId}, ${batch.id}, ${yield* uuid}, ${failure.status}, 1, ${conflict})`.pipe(
      Effect.orDie,
    )
    const receipt = yield* loadReceipt(userId, appId, batch.id)
    if (!receipt) return yield* Effect.die(new Error('Failed to record a sync batch receipt'))
    return yield* ackFromReceipt(receipt)
  })

  const mutationStatements = Effect.fnUntraced(function* (
    userId: string,
    appId: string,
    scope: Fragment,
    apply: Fragment,
    mutation: Mutation,
  ) {
    const document = sql`${scope} AND collection = ${mutation.collection} AND id = ${mutation.documentId}`
    let patched = sql`COALESCE((SELECT data FROM sync_documents WHERE ${document}), '{}')`
    for (const [field, value] of Object.entries(mutation.set ?? {})) {
      patched = sql`json_set(${patched}, ${`$.${field}`}, json(${yield* encodeJson(value).pipe(Effect.orDie)}))`
    }
    for (const field of mutation.unset ?? [])
      patched = sql`json_remove(${patched}, ${`$.${field}`})`
    const value = yield* encodeObject(mutation.value ?? {}).pipe(Effect.orDie)
    const failures: Array<Fragment> = []
    if (mutation.operation === 'insert') {
      failures.push(sql`EXISTS (SELECT 1 FROM sync_documents WHERE ${document})`)
      failures.push(sql`length(CAST(${value} AS BLOB)) > 16384`)
    } else if (mutation.operation === 'update') {
      failures.push(
        sql`NOT EXISTS (SELECT 1 FROM sync_documents WHERE ${document} AND deleted = 0)`,
      )
      failures.push(sql`length(CAST(${patched} AS BLOB)) > 16384`)
    }
    if (mutation.expectedRevision !== undefined) {
      failures.push(
        sql`COALESCE((SELECT revision FROM sync_documents WHERE ${document}), 0) != ${mutation.expectedRevision}`,
      )
    }
    const statements: Array<Statement<object>> = []
    if (failures.length > 0) {
      const failure = sql.or(failures)
      statements.push(
        sql`INSERT INTO sync_batch_abort(deny) SELECT NULL WHERE ${apply} AND (${failure})`,
      )
    }
    statements.push(
      mutation.operation === 'update'
        ? sql`UPDATE sync_documents SET data = ${patched}, revision = revision + 1 WHERE ${document} AND ${apply}`
        : mutation.operation === 'insert'
          ? sql`INSERT INTO sync_documents(user_id, app_id, collection, id, data, revision, deleted)
            SELECT ${userId}, ${appId}, ${mutation.collection}, ${mutation.documentId}, ${value}, 1, 0 WHERE ${apply}`
          : sql`INSERT INTO sync_documents(user_id, app_id, collection, id, data, revision, deleted)
            SELECT ${userId}, ${appId}, ${mutation.collection}, ${mutation.documentId}, NULL, 1, 1 WHERE ${apply}
            ON CONFLICT(user_id, app_id, collection, id) DO UPDATE SET data = NULL, deleted = 1, revision = revision + 1`,
    )
    return statements
  })

  const applyBatch = Effect.fnUntraced(function* (
    userId: string,
    appId: string,
    batch: Batch,
    initialRows: ReadonlyArray<StateRow>,
  ) {
    const attempt = yield* uuid
    const scope = sql`user_id = ${userId} AND app_id = ${appId}`
    const initialRevisions = new Map(
      initialRows.map(row => [documentKey(row.collection, row.id), row.revision] as const),
    )
    const stale = batch.mutations.some(
      mutation =>
        (initialRevisions.get(documentKey(mutation.collection, mutation.documentId)) ?? 0) !==
        mutation.baseRevision,
    )
    const apply = sql`EXISTS (SELECT 1 FROM sync_receipts WHERE ${scope} AND id = ${batch.id} AND attempt = ${attempt} AND status = 'accepted')`
    const statements: Array<Statement<object>> = [
      sql`INSERT OR IGNORE INTO sync_receipts(user_id, app_id, id, attempt, status, stale, conflict)
        VALUES (${userId}, ${appId}, ${batch.id}, ${attempt}, 'accepted', ${stale ? 1 : 0}, NULL)`,
    ]
    for (const mutation of batch.mutations) {
      statements.push(...(yield* mutationStatements(userId, appId, scope, apply, mutation)))
    }
    const documents = sql`(
      SELECT json_group_array(json_object(
        'collection', collection,
        'id', id,
        'data', json(data),
        'revision', revision,
        'deleted', deleted
      ))
      FROM sync_documents
      WHERE ${scope} AND (${keyCondition(batch.mutations)})
    )`
    statements.push(sql`INSERT INTO sync_changes(user_id, app_id, batch_id, documents)
      SELECT ${userId}, ${appId}, ${batch.id}, ${documents} WHERE ${apply}`)

    const outcome = yield* Effect.result(sql.batch(statements))
    if (Result.isFailure(outcome)) {
      const rows = yield* loadStates(userId, appId, batch.mutations)
      const failure = validateBatch(batch, rows)
      if (failure) return yield* recordFailure(userId, appId, batch, failure)
      return yield* Effect.die(outcome.failure)
    }
    const receipt = yield* loadReceipt(userId, appId, batch.id)
    if (!receipt) return yield* Effect.die(new Error('Missing sync batch receipt'))
    return yield* ackFromReceipt(receipt)
  })

  const exchange = Effect.fn('Sync.exchange')(function* (
    userId: string,
    appId: string,
    input: Input,
  ) {
    if (
      input.batches.some(batch =>
        batch.mutations.some(
          mutation =>
            (mutation.operation === 'insert' && mutation.value === undefined) ||
            Object.keys(mutation.set ?? {}).length > 64,
        ),
      )
    )
      return yield* badRequest('Insert requires an object; updates may change at most 64 fields')
    const acks: Array<Ack> = []
    for (const batch of input.batches) {
      const existing = yield* loadReceipt(userId, appId, batch.id)
      if (existing) {
        acks.push(yield* ackFromReceipt(existing))
        continue
      }
      const rows = yield* loadStates(userId, appId, batch.mutations)
      const failure = validateBatch(batch, rows)
      acks.push(
        failure
          ? yield* recordFailure(userId, appId, batch, failure)
          : yield* applyBatch(userId, appId, batch, rows),
      )
    }
    const rows = yield* sql`SELECT seq, batch_id, documents FROM sync_changes
      WHERE user_id = ${userId} AND app_id = ${appId} AND seq > ${input.cursor} ORDER BY seq LIMIT 65`.pipe(
      Effect.flatMap(decodeChangeRows),
      Effect.orDie,
    )
    const changes = rows.slice(0, 64).map(row => ({
      seq: row.seq,
      batchId: row.batch_id,
      documents: row.documents.map(document => ({
        ...document,
        deleted: document.deleted === 1,
      })),
    }))
    return { acks, changes, cursor: changes.at(-1)?.seq ?? input.cursor, hasMore: rows.length > 64 }
  })
  return { exchange }
}
