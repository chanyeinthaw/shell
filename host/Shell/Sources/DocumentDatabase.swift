import Foundation
import GRDB

nonisolated private struct LegacyDocumentMutation: Decodable {
  let id: String
  let collection: String
  let documentId: String
  let operation: DocumentMutation.Operation
  let baseRevision: Int
  let value: [String: DocumentValue]?
  let set: [String: DocumentValue]?
  let unset: [String]?
}

/// One account's local document databases. GRDB serializes all writes, including outbox changes.
nonisolated final class DocumentDatabase: Sendable {
  private let queue: DatabaseQueue

  init(path: String) throws {
    queue = try DatabaseQueue(path: path)
    var migrator = DatabaseMigrator()
    migrator.registerMigration("documents-v1") { db in
      try db.execute(sql: """
        CREATE TABLE documents (
          app TEXT NOT NULL, collection TEXT NOT NULL, id TEXT NOT NULL,
          confirmed TEXT, revision INTEGER NOT NULL DEFAULT 0, deleted INTEGER NOT NULL DEFAULT 0,
          local TEXT, PRIMARY KEY(app, collection, id)
        );
        CREATE TABLE outbox (
          seq INTEGER PRIMARY KEY AUTOINCREMENT, app TEXT NOT NULL,
          id TEXT NOT NULL UNIQUE, collection TEXT NOT NULL, document_id TEXT NOT NULL,
          mutation TEXT NOT NULL, acknowledged_seq INTEGER, failure TEXT
        );
        CREATE INDEX outbox_scope ON outbox(app, seq);
        CREATE TABLE cursors (app TEXT PRIMARY KEY, seq INTEGER NOT NULL DEFAULT 0);
        """)
    }
    migrator.registerMigration("documents-v2") { db in
      try db.execute(sql: """
        CREATE TABLE outbox_v2 (
          seq INTEGER PRIMARY KEY AUTOINCREMENT, app TEXT NOT NULL,
          id TEXT NOT NULL UNIQUE, batch TEXT NOT NULL,
          acknowledged_seq INTEGER, failure TEXT, conflict TEXT
        );
        """)
      let rows = try Row.fetchAll(db, sql: "SELECT * FROM outbox ORDER BY seq")
      for row in rows {
        let legacy = try JSONDecoder().decode(LegacyDocumentMutation.self, from: Data((row["mutation"] as String).utf8))
        let mutation = DocumentMutation(
          collection: legacy.collection,
          documentId: legacy.documentId,
          operation: legacy.operation,
          baseRevision: legacy.baseRevision,
          expectedRevision: nil,
          value: legacy.value,
          set: legacy.set,
          unset: legacy.unset,
        )
        let batch = DocumentBatch(id: legacy.id, mutations: [mutation])
        try db.execute(sql: """
          INSERT INTO outbox_v2(seq,app,id,batch,acknowledged_seq,failure)
          VALUES (?,?,?,?,?,?)
          """, arguments: [row["seq"], row["app"], legacy.id, try Self.encoded(batch), row["acknowledged_seq"], row["failure"]])
      }
      try db.execute(sql: "DROP TABLE outbox")
      try db.execute(sql: "ALTER TABLE outbox_v2 RENAME TO outbox")
      try db.execute(sql: "CREATE INDEX outbox_scope ON outbox(app, seq)")
    }
    try migrator.migrate(queue)
  }

  static func encoded(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return String(decoding: try encoder.encode(value), as: UTF8.self)
  }

  private static func object(_ value: String?) throws -> [String: DocumentValue]? {
    try value.map { try JSONDecoder().decode([String: DocumentValue].self, from: Data($0.utf8)) }
  }

  static func validateName(_ name: String) throws {
    guard name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]{0,63}/) != nil else {
      throw DocumentError.invalid("Names must start with a letter or underscore and contain at most 64 letters, digits, or underscores")
    }
  }

  private static func validateID(_ id: String) throws {
    guard !id.isEmpty, id.utf16.count <= 256 else { throw DocumentError.invalid("Document ID must contain 1–256 characters") }
  }

  private static func apply(_ mutation: DocumentMutation, to value: inout [String: DocumentValue]?) {
    switch mutation.operation {
    case .insert: value = mutation.value
    case .update:
      if var current = value {
        for (key, field) in mutation.set ?? [:] { current[key] = field }
        for key in mutation.unset ?? [] { current.removeValue(forKey: key) }
        value = current
      }
    case .delete: value = nil
    }
  }

  /// Acknowledged batches remain overlaid until their change-log position has been pulled.
  /// Revision-zero rows only exist while a non-failed batch overlays them.
  private static func rebuild(_ db: Database, app: String, collection: String, id: String) throws {
    let row = try Row.fetchOne(db, sql: "SELECT confirmed, revision FROM documents WHERE app=? AND collection=? AND id=?", arguments: [app, collection, id])
    var value = try object(row?["confirmed"])
    var pending = false
    let rows = try Row.fetchAll(db, sql: "SELECT batch FROM outbox WHERE app=? AND failure IS NULL ORDER BY seq", arguments: [app])
    for row in rows {
      let batch = try JSONDecoder().decode(DocumentBatch.self, from: Data((row["batch"] as String).utf8))
      for mutation in batch.mutations where mutation.collection == collection && mutation.documentId == id {
        pending = true
        apply(mutation, to: &value)
      }
    }
    if !pending, (row?["revision"] ?? 0) == 0 {
      try db.execute(sql: "DELETE FROM documents WHERE app=? AND collection=? AND id=?", arguments: [app, collection, id])
      return
    }
    let local = try value.map { try encoded($0) }
    try db.execute(sql: "UPDATE documents SET local=? WHERE app=? AND collection=? AND id=?", arguments: [local, app, collection, id])
  }

  func get(app: String, collection: String, id: String) throws -> DocumentEntry? {
    try Self.validateName(collection)
    try Self.validateID(id)
    return try queue.read { db in
      guard let row = try Row.fetchOne(db, sql: "SELECT local, revision FROM documents WHERE app=? AND collection=? AND id=?", arguments: [app, collection, id]),
            let value = try Self.object(row["local"]) else { return nil }
      return DocumentEntry(id: id, value: value, revision: row["revision"])
    }
  }

  private struct Key: Hashable { let collection: String; let id: String }
  private struct PendingState {
    var value: [String: DocumentValue]?
    var exists: Bool
    let baseRevision: Int
  }

  /// Validates and commits one ordered batch and its outbox row in a single SQLite transaction.
  func batch(app: String, writes: [DocumentWrite]) throws {
    guard (1...10).contains(writes.count) else { throw DocumentError.invalid("A batch requires 1–10 mutations") }
    for write in writes {
      try Self.validateName(write.collection)
      try Self.validateID(write.id)
      guard write.operation != nil else { throw DocumentError.invalid("Batch mutations require an operation") }
      for key in Array((write.set ?? [:]).keys) + (write.unset ?? []) { try Self.validateName(key) }
      guard (write.set?.count ?? 0) <= 64, (write.unset?.count ?? 0) <= 64 else { throw DocumentError.invalid("Updates may change at most 64 fields") }
    }
    try queue.write { db in
      var states: [Key: PendingState] = [:]
      var order: [Key] = []
      var mutations: [DocumentMutation] = []
      for write in writes {
        let key = Key(collection: write.collection, id: write.id)
        if states[key] == nil {
          let row = try Row.fetchOne(db, sql: "SELECT local, revision FROM documents WHERE app=? AND collection=? AND id=?", arguments: [app, write.collection, write.id])
          states[key] = PendingState(value: try Self.object(row?["local"]), exists: row != nil, baseRevision: row?["revision"] ?? 0)
          order.append(key)
        }
        guard var state = states[key], let operation = write.operation else { continue }
        switch operation {
        case .insert:
          if state.exists { throw DocumentError.exists }
          guard let value = write.value else { throw DocumentError.invalid("Insert requires an object") }
          state.value = value
        case .update:
          guard var current = state.value else { throw DocumentError.missing }
          for (field, value) in write.set ?? [:] { current[field] = value }
          for field in write.unset ?? [] { current.removeValue(forKey: field) }
          state.value = current
        case .delete:
          state.value = nil
        }
        // Even a delete creates a tombstone, so the ID remains unavailable to later inserts.
        state.exists = true
        states[key] = state
        mutations.append(DocumentMutation(
          collection: write.collection,
          documentId: write.id,
          operation: operation,
          baseRevision: state.baseRevision,
          expectedRevision: write.expectedRevision,
          value: operation == .insert ? write.value : nil,
          set: operation == .update ? write.set : nil,
          unset: operation == .update ? write.unset : nil,
        ))
      }
      for key in order {
        if let value = states[key]?.value, try Self.encoded(value).utf8.count > 16384 { throw DocumentError.tooLarge }
      }
      let batch = DocumentBatch(id: UUID().uuidString, mutations: mutations)
      for key in order {
        try db.execute(sql: "INSERT OR IGNORE INTO documents(app,collection,id) VALUES (?,?,?)", arguments: [app, key.collection, key.id])
      }
      try db.execute(sql: "INSERT INTO outbox(app,id,batch) VALUES (?,?,?)", arguments: [app, batch.id, try Self.encoded(batch)])
      for key in order {
        try Self.rebuild(db, app: app, collection: key.collection, id: key.id)
        let updated = try String.fetchOne(db, sql: "SELECT local FROM documents WHERE app=? AND collection=? AND id=?", arguments: [app, key.collection, key.id])
        if let updated, updated.utf8.count > 16384 { throw DocumentError.tooLarge }
      }
    }
  }

  /// Keyset pagination, stable by document ID within equal sort values. Fields are top-level JSON scalars.
  func query(app: String, request: DocumentQuery) throws -> DocumentPage {
    try Self.validateName(request.collection)
    let limit = request.limit ?? 50
    guard (1...200).contains(limit), (request.whereFilters?.count ?? 0) <= 16 else { throw DocumentError.invalid("Query limit is 1–200, with at most 16 filters") }
    var sql = "SELECT id, local, revision"
    var args: [DatabaseValue] = []
    var order = "id"
    if let direction = request.orderBy?.direction, direction != "asc" && direction != "desc" { throw DocumentError.invalid("Sort direction must be asc or desc") }
    let descending = request.orderBy?.direction == "desc"
    if let field = request.orderBy?.field {
      try Self.validateName(field)
      order = "json_extract(local, ?)"
      args.append("$.\(field)".databaseValue)
    }
    sql += ", \(order) AS sort_value FROM documents WHERE app=? AND collection=? AND local IS NOT NULL"
    args += [app.databaseValue, request.collection.databaseValue]
    for filter in request.whereFilters ?? [] {
      try Self.validateName(filter.field)
      if filter.op == "in" {
        guard case let .array(values) = filter.value, values.count <= 100 else { throw DocumentError.invalid("An in filter requires at most 100 scalar values") }
        if values.isEmpty { sql += " AND 0"; continue }
        let nonNull = values.filter { $0 != .null }
        var choices: [String] = []
        if !nonNull.isEmpty {
          choices.append("json_extract(local, ?) IN (\(Array(repeating: "?", count: nonNull.count).joined(separator: ",")))")
          args.append("$.\(filter.field)".databaseValue)
          args += try nonNull.map { try Self.scalar($0) }
        }
        if nonNull.count != values.count {
          choices.append("json_extract(local, ?) IS NULL")
          args.append("$.\(filter.field)".databaseValue)
        }
        sql += " AND (\(choices.joined(separator: " OR ")))"
        continue
      }
      let operators = ["eq": "IS", "ne": "IS NOT", "gt": ">", "gte": ">=", "lt": "<", "lte": "<="]
      guard let comparison = operators[filter.op] else { throw DocumentError.invalid("Unsupported filter operator") }
      sql += " AND json_extract(local, ?) \(comparison) ?"
      args += ["$.\(filter.field)".databaseValue, try Self.scalar(filter.value)]
    }
    if let search = request.search, !search.text.isEmpty {
      guard !search.fields.isEmpty, search.fields.count <= 8, search.text.count <= 256 else { throw DocumentError.invalid("Search requires 1–8 fields and at most 256 characters") }
      var expressions: [String] = []
      let text = search.text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
      for field in search.fields {
        try Self.validateName(field)
        expressions.append("CAST(json_extract(local, ?) AS TEXT) LIKE ? ESCAPE '\\'")
        args += ["$.\(field)".databaseValue, "%\(text)%".databaseValue]
      }
      sql += " AND (\(expressions.joined(separator: " OR ")))"
    }
    // Cursor predicates use the same expression as ORDER BY; values are parameters, never SQL.
    if let cursor = request.cursor {
      guard let data = Data(base64Encoded: cursor) else { throw DocumentError.invalid("Invalid cursor") }
      let position = try JSONDecoder().decode(Cursor.self, from: data)
      let expression = request.orderBy.map { _ in "json_extract(local, ?)" } ?? "id"
      let fieldArg = request.orderBy.map { "$.\($0.field)".databaseValue }
      let value = try Self.scalar(position.value)
      let comparison = descending ? "<" : ">"
      sql += " AND ("
      if position.value == .null {
        sql += descending ? "0" : "\(expression) IS NOT NULL"
        if !descending, let fieldArg { args.append(fieldArg) }
      } else {
        sql += "\(expression) \(comparison) ?"
        if let fieldArg { args.append(fieldArg) }; args.append(value)
        if descending { sql += " OR \(expression) IS NULL"; if let fieldArg { args.append(fieldArg) } }
      }
      sql += " OR (\(expression) IS ? AND id > ?))"
      if let fieldArg { args.append(fieldArg) }; args += [value, position.id.databaseValue]
    }
    sql += " ORDER BY sort_value \(descending ? "DESC" : "ASC"), id ASC LIMIT ?"
    args.append((limit + 1).databaseValue)
    return try queue.read { db in
      let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
      let page = Array(rows.prefix(limit))
      let entries = try page.map { row -> DocumentEntry in
        let value: String = row["local"]
        return DocumentEntry(
          id: row["id"],
          value: try JSONDecoder().decode([String: DocumentValue].self, from: Data(value.utf8)),
          revision: row["revision"],
        )
      }
      var cursor: String?
      if rows.count > limit, let last = page.last {
        let sort: DatabaseValue = last["sort_value"]
        let position = Cursor(id: last["id"], value: Self.jsonScalar(sort))
        cursor = Data(try Self.encoded(position).utf8).base64EncodedString()
      }
      return DocumentPage(documents: entries, cursor: cursor)
    }
  }

  private struct Cursor: Codable { let id: String; let value: DocumentValue }
  private static func scalar(_ value: DocumentValue) throws -> DatabaseValue {
    switch value {
    case .null: .null
    case let .bool(v): v.databaseValue
    case let .number(v): v.databaseValue
    case let .string(v): v.databaseValue
    default: throw DocumentError.invalid("Query values must be strings, numbers, booleans, or null")
    }
  }
  private static func jsonScalar(_ value: DatabaseValue) -> DocumentValue {
    switch value.storage {
    case .null: .null
    case let .int64(v): .number(Double(v))
    case let .double(v): .number(v)
    case let .string(v): .string(v)
    case .blob: .null
    }
  }

  func register(app: String) throws -> Bool {
    try queue.write { db in
      try db.execute(sql: "INSERT OR IGNORE INTO cursors(app,seq) VALUES (?,0)", arguments: [app])
      return db.changesCount > 0
    }
  }

  func apps() throws -> [String] {
    try queue.read { try String.fetchAll($0, sql: "SELECT DISTINCT app FROM documents UNION SELECT app FROM cursors") }
  }

  /// Pending batches stay whole: a byte budget can stop after a batch boundary, never inside one.
  func request(app: String) throws -> DocumentSyncRequest {
    try queue.read { db in
      let cursor = try Int.fetchOne(db, sql: "SELECT seq FROM cursors WHERE app=?", arguments: [app]) ?? 0
      let rows = try String.fetchAll(db, sql: "SELECT batch FROM outbox WHERE app=? AND failure IS NULL AND acknowledged_seq IS NULL ORDER BY seq LIMIT 10", arguments: [app])
      var batches: [DocumentBatch] = []
      var bytes = 128
      for row in rows {
        if !batches.isEmpty && bytes + row.utf8.count > 196_608 { break }
        bytes += row.utf8.count + 1
        batches.append(try JSONDecoder().decode(DocumentBatch.self, from: Data(row.utf8)))
      }
      return DocumentSyncRequest(cursor: cursor, batches: batches)
    }
  }

  /// Acks, pulled batch snapshots, cursor advancement, outbox cleanup, and rebuilding share one transaction.
  func apply(app: String, reply: DocumentSyncReply) throws -> Set<String> {
    try queue.write { db in
      var touched: Set<String> = []
      for ack in reply.acks {
        if ack.status == "accepted" {
          guard let seq = ack.seq else { throw DocumentError.invalid("Server omitted an accepted batch's revision") }
          try db.execute(sql: "UPDATE outbox SET acknowledged_seq=? WHERE app=? AND id=?", arguments: [seq, app, ack.id])
        } else {
          let conflict = try ack.conflict.map { try Self.encoded($0) }
          try db.execute(sql: "UPDATE outbox SET failure=?, conflict=? WHERE app=? AND id=?", arguments: [ack.status, conflict, app, ack.id])
        }
      }
      for change in reply.changes {
        for document in change.documents {
          try db.execute(sql: """
            INSERT INTO documents(app,collection,id,confirmed,revision,deleted) VALUES (?,?,?,?,?,?)
            ON CONFLICT(app,collection,id) DO UPDATE SET confirmed=excluded.confirmed, revision=excluded.revision, deleted=excluded.deleted
            """, arguments: [app, document.collection, document.id, try document.data.map { try Self.encoded($0) }, document.revision, document.deleted])
          touched.insert(document.collection)
        }
      }
      let pending = try Row.fetchAll(db, sql: "SELECT batch FROM outbox WHERE app=?", arguments: [app])
      try db.execute(sql: "DELETE FROM outbox WHERE app=? AND acknowledged_seq <= ?", arguments: [app, reply.cursor])
      try db.execute(sql: "INSERT INTO cursors(app,seq) VALUES (?,?) ON CONFLICT(app) DO UPDATE SET seq=excluded.seq", arguments: [app, reply.cursor])
      var keys = Set(reply.changes.flatMap { change in change.documents.map { Key(collection: $0.collection, id: $0.id) } })
      for row in pending {
        let batch = try JSONDecoder().decode(DocumentBatch.self, from: Data((row["batch"] as String).utf8))
        for mutation in batch.mutations { keys.insert(Key(collection: mutation.collection, id: mutation.documentId)) }
      }
      for key in keys {
        try Self.rebuild(db, app: app, collection: key.collection, id: key.id)
        touched.insert(key.collection)
      }
      return touched
    }
  }

  func status(app: String, syncing: Bool = false, error: String? = nil) throws -> DocumentSyncStatus {
    try queue.read { db in
      let pending = try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE app=? AND failure IS NULL", arguments: [app]) ?? 0
      let failed = try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE app=? AND failure IS NOT NULL", arguments: [app]) ?? 0
      return DocumentSyncStatus(pending: pending, failed: failed, syncing: syncing, error: error)
    }
  }

  func discardFailure(app: String, id: String) throws -> [String] {
    try queue.write { db in
      guard let encoded = try String.fetchOne(db, sql: "DELETE FROM outbox WHERE app=? AND id=? AND failure IS NOT NULL RETURNING batch", arguments: [app, id]) else { return [] }
      let batch = try JSONDecoder().decode(DocumentBatch.self, from: Data(encoded.utf8))
      for key in Set(batch.mutations.map { Key(collection: $0.collection, id: $0.documentId) }) {
        try Self.rebuild(db, app: app, collection: key.collection, id: key.id)
      }
      return Array(Set(batch.mutations.map(\.collection))).sorted()
    }
  }

  func failures(app: String) throws -> [DocumentSyncFailure] {
    try queue.read { db in
      try Row.fetchAll(db, sql: "SELECT batch,failure,conflict FROM outbox WHERE app=? AND failure IS NOT NULL ORDER BY seq", arguments: [app]).map { row in
        let conflict: String? = row["conflict"]
        return DocumentSyncFailure(
          batch: try JSONDecoder().decode(DocumentBatch.self, from: Data((row["batch"] as String).utf8)),
          reason: row["failure"],
          conflict: try conflict.map { try JSONDecoder().decode(DocumentConflict.self, from: Data($0.utf8)) },
        )
      }
    }
  }
}
