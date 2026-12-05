# Shell SDK

The SDK uses Effect 4. Apps declare their required host API in `package.json`; document storage requires `shell.minHostApi: 4`.

## Import paths

| Path | Service | Contents |
| --- | --- | --- |
| `@shell/sdk/native` | `Native.Native`, `Native.live` | Camera, scanning, UI, haptics, notifications, Keychain, biometric checks, app chrome |
| `@shell/sdk/auth` | `Auth.Auth`, `Auth.live` | Signed-in user and app identity token |
| `@shell/sdk/storage` | `Storage.Storage`, `Storage.live` | Local document database and sync status |
| `@shell/sdk/http` | `Http.live` | Native-backed Effect HTTP client |

Each domain works independently. `@shell/sdk` still exports the aggregate `Shell` service and the domain namespaces. `Shell.live` also provides the domain services. Existing root imports keep working.

Promise entry points are `@shell/sdk/native/promise`, `@shell/sdk/auth/promise`, and `@shell/sdk/storage/promise`. The existing `@shell/sdk/promise` aggregate is also available. Effect is a peer dependency for both APIs.

## Local documents

Shell owns SQLite storage in the native iOS host. A database belongs to one signed-in user and one mini app. The host supplies the app ID; the app cannot select another user or app's database.

```ts
import { Effect, Schema } from 'effect'
import * as Storage from '@shell/sdk/storage'

const Note = Schema.Struct({
  title: Schema.String,
  pinned: Schema.Boolean,
  body: Schema.optionalKey(Schema.String),
})

const program = Effect.gen(function* () {
  const db = (yield* Storage.Storage).database
  const notes = db.collection('notes', Note)
  const id = crypto.randomUUID()

  yield* notes.insert(id, { title: 'Shopping', pinned: false })
  yield* notes.update(id, { set: { body: 'Milk and eggs' } })
  const note = yield* notes.get(id) // Option<{ id, value: Note, revision }>

  return yield* notes.query({
    where: [{ field: 'pinned', op: 'eq', value: false }],
    orderBy: { field: 'title', direction: 'asc' },
    search: { text: 'milk', fields: ['body'] },
    limit: 20,
  })
}).pipe(Effect.provide(Storage.live))
```

`collection(name, schema)` creates a typed handle. Collections do not need registration or backend SQL schemas. Schemas describe JSON objects, including nested objects and arrays. This version accepts codecs whose decoded and encoded types are the same; use strings for dates. Schema changes and data migrations belong to the app.

| Operation | Result |
| --- | --- |
| `get(id)` | `Option<{ id, value: A, revision }>` |
| `insert(id, value, options?)` | Save a new document locally; an existing or deleted ID fails |
| `update(id, { set?, unset? }, options?)` | Set or remove named top-level fields; the document must exist |
| `remove(id, options?)` | Delete locally and enqueue a tombstone |
| `query(options?)` | `{ documents: [{ id, value, revision }], cursor? }` |
| `watch(options?)` | An Effect Stream with an initial query result and updates after local or remote changes |

Reads are decoded through the app schema. Inserts are encoded through it. Updates validate the merged local value but send only the named fields. Invalid schema values fail with `ShellError`; data is never silently reset. `unset` is typed to optional fields. Nested objects and arrays are replaced as individual field values, rather than edited internally.

Every returned entry exposes `revision`, the latest confirmed server revision known to this device. Pass it back as `expectedRevision` when a write must not overwrite newer server data:

```ts
const entry = yield* notes.get(id)
if (Option.isSome(entry)) {
  yield* notes.update(
    id,
    { set: { pinned: true } },
    { expectedRevision: entry.value.revision },
  )
}
```

Queries support `eq`, `ne`, `gt`, `gte`, `lt`, `lte`, and `in`, one sort field, and keyset pagination. `where` filters are ANDed. Search matches a literal substring in any supplied field, with SQLite's default ASCII case-insensitive matching. `%` and `_` in search text are treated literally. All queries run locally.

Use a returned cursor with the same query options. Pagination is not a frozen snapshot; writes between pages can change the results. A watcher observes one page, not a live cursor spanning the entire collection. On a fresh device, queries may initially be empty while data downloads; use `watch` or await `db.sync` when a completed online sync is required.

Limits: 16 KiB per document, identifier-style collection and field names of at most 64 characters, document IDs of 1–256 UTF-16 code units, up to 64 fields per update, 16 filters, and 1–200 results per page, defaulting to 50. An `in` filter accepts up to 100 scalar values. Search accepts up to eight fields and 256 characters.

## Atomic batches

`db.batch` commits 1–10 ordered mutations together. Mutation builders use the same schemas as their collections:

```ts
yield* db.batch([
  cards.updateMutation(cardId, { set: { due, interval } }, { expectedRevision: card.revision }),
  reviews.insertMutation(reviewId, review),
  undo.insertMutation(undoId, undoRecord),
  counters.updateMutation(day, { set: { reviews: nextCount } }, { expectedRevision: counter.revision }),
])
```

The batch commits locally in one SQLite transaction, uploads as one unit, applies on the backend in one atomic D1 batch, and reaches other devices as one indivisible change. If any mutation is invalid, none of the batch is queued locally. Single `insert`, `update`, and `remove` calls are batches of one.

Each mutation may pass `expectedRevision`. On the server the expected revision is checked in batch order; mutations earlier in the same batch are visible to later checks. A new document's first revision is `1`, so `expectedRevision: 0` on an insert makes “must be absent” explicit. Deletes of absent IDs remain accepted when unchecked, matching last-write-wins tombstones.

If any expected revision or operation precondition fails, the whole batch is rejected. Nothing from it applies on the server, the local optimistic view rolls back to confirmed server data plus any other pending writes, and the batch appears in `db.failures` with its complete payload. The failure's `conflict` names the collection and document and carries `expectedRevision`, `actualRevision`, `deleted`, and `reason`.

Mutations without `expectedRevision` keep the existing field-merge behavior. Updates to different top-level fields merge. For the same field, the last server-accepted mutation wins; device clocks do not decide. Deleted IDs cannot be recreated by a stale insert or update. Copy a document to a new ID to restore it.

## Sync

A write succeeds after the local documents and outbox batch commit in one SQLite transaction. Closing a mini app, killing Shell, or losing connectivity preserves pending writes. Deleting the Shell installation removes any local data that has not reached the backend.

Shell sends local batches immediately while active, retries through its regular sync pass, and pulls remote changes every 15 seconds while foregrounded. It also syncs on launch, return to foreground, connectivity recovery, and pull-to-sync. iOS suspension can delay uploads. Pull-to-sync also restores the installed-app library; it does not check app versions. App updates remain available through **Check for Update** in an app's long-press menu.

The database exposes:

- `sync`: drain queued writes and pull currently available remote changes; fails visibly if offline.
- `status`: `{ pending, failed, syncing, error? }`.
- `statusChanges`: a Stream of sync status.
- `failures`: rejected batches, including their payload, server reason, and conflict details when present.
- `discardFailure(id)`: remove a retained rejection after recovering its payload or deciding to discard it. This never removes pending writes.

Confirmed server data is stored separately from pending edits. Incoming changes are applied atomically by batch and pending mutations are replayed over them. An acknowledged batch remains overlaid until its change-log snapshot has arrived, including across paginated pulls. Pull pages change at batch boundaries, never inside a batch.

Rejected batches are retained for recovery and excluded from automatic retries. Recover a rejected payload into a new batch with new mutation IDs or discard it. Affected local views return to the confirmed data plus any remaining accepted or pending edits.

The backend atomically applies each batch, records a deduplication receipt, and appends one change-log snapshot containing every touched document. Retrying a batch ID cannot apply it twice. Documents, tombstones, change history, and receipts are scoped to user and app. This version retains history and receipts; compaction is not implemented.

Removing a mini app or clearing its web data does not erase its document database. Signing out stops the account's sync engine and keeps its local database for the next sign-in. New installations can download confirmed documents after the app library is restored.

## Promise storage

```ts
import { Schema } from 'effect'
import { database } from '@shell/sdk/storage/promise'

const notes = database.collection('notes', Schema.Struct({ title: Schema.String }))
await notes.insert(crypto.randomUUID(), { title: 'Shopping' })
const page = await notes.query({ limit: 20 })
const status = await database.status()
```

`get` returns an entry or `null` when absent. `watch(listener, query?)` returns an unsubscribe function. Promise collections expose the same mutation builders for `database.batch(mutations)`. Schema and host failures reject with `ShellError`.
