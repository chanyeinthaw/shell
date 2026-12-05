import Foundation
import GRDB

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

  /// Acknowledged mutations remain overlaid until their change-log position has been pulled.
  private static func rebuild(_ db: Database, app: String, collection: String, id: String) throws {
    let confirmed = try String.fetchOne(db, sql: "SELECT confirmed FROM documents WHERE app=? AND collection=? AND id=?", arguments: [app, collection, id])
    var value = try object(confirmed)
    let rows = try Row.fetchAll(db, sql: "SELECT mutation FROM outbox WHERE app=? AND collection=? AND document_id=? AND failure IS NULL ORDER BY seq", arguments: [app, collection, id])
    for row in rows {
      let mutation = try JSONDecoder().decode(DocumentMutation.self, from: Data((row["mutation"] as String).utf8))
      switch mutation.operation {
      case .insert: if value == nil { value = mutation.value }
      case .update:
        if var current = value {
          for (key, field) in mutation.set ?? [:] { current[key] = field }
          for key in mutation.unset ?? [] { current.removeValue(forKey: key) }
          value = current
        }
      case .delete: value = nil
      }
    }
    let local = try value.map { try encoded($0) }
    try db.execute(sql: "UPDATE documents SET local=? WHERE app=? AND collection=? AND id=?", arguments: [local, app, collection, id])
  }

  func get(app: String, collection: String, id: String) throws -> [String: DocumentValue]? {
    try Self.validateName(collection)
    try Self.validateID(id)
    return try queue.read { db in
      try Self.object(String.fetchOne(db, sql: "SELECT local FROM documents WHERE app=? AND collection=? AND id=?", arguments: [app, collection, id]))
    }
  }

  func write(app: String, request: DocumentWrite, operation: DocumentMutation.Operation) throws {
    try Self.validateName(request.collection)
    try Self.validateID(request.id)
    for key in Array((request.set ?? [:]).keys) + (request.unset ?? []) { try Self.validateName(key) }
    guard (request.set?.count ?? 0) <= 64, (request.unset?.count ?? 0) <= 64 else { throw DocumentError.invalid("Updates may change at most 64 fields") }
    try queue.write { db in
      let row = try Row.fetchOne(db, sql: "SELECT local, revision FROM documents WHERE app=? AND collection=? AND id=?", arguments: [app, request.collection, request.id])
      let local: String? = row?["local"]
      if operation == .insert && row != nil { throw DocumentError.exists }
      if operation == .update && local == nil { throw DocumentError.missing }
      if operation == .insert && request.value == nil { throw DocumentError.invalid("Insert requires an object") }
      let mutation = DocumentMutation(id: UUID().uuidString, collection: request.collection, documentId: request.id, operation: operation, baseRevision: row?["revision"] ?? 0, value: operation == .insert ? request.value : nil, set: operation == .update ? request.set : nil, unset: operation == .update ? request.unset : nil)
      try db.execute(sql: "INSERT OR IGNORE INTO documents(app,collection,id) VALUES (?,?,?)", arguments: [app, request.collection, request.id])
      try db.execute(sql: "INSERT INTO outbox(app,id,collection,document_id,mutation) VALUES (?,?,?,?,?)", arguments: [app, mutation.id, request.collection, request.id, try Self.encoded(mutation)])
      try Self.rebuild(db, app: app, collection: request.collection, id: request.id)
      let updated = try String.fetchOne(db, sql: "SELECT local FROM documents WHERE app=? AND collection=? AND id=?", arguments: [app, request.collection, request.id])
      if let updated, updated.utf8.count > 16384 { throw DocumentError.tooLarge }
    }
  }

  /// Keyset pagination, stable by document ID within equal sort values. Fields are top-level JSON scalars.
  func query(app: String, request: DocumentQuery) throws -> DocumentPage {
    try Self.validateName(request.collection)
    let limit = request.limit ?? 50
    guard (1...200).contains(limit), (request.whereFilters?.count ?? 0) <= 16 else { throw DocumentError.invalid("Query limit is 1–200, with at most 16 filters") }
    var sql = "SELECT id, local"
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
      let entries = try page.map { row -> DocumentPage.Entry in
        let value: String = row["local"]
        return DocumentPage.Entry(id: row["id"], value: try JSONDecoder().decode([String: DocumentValue].self, from: Data(value.utf8)))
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

  func request(app: String) throws -> DocumentSyncRequest {
    try queue.read { db in
      let cursor = try Int.fetchOne(db, sql: "SELECT seq FROM cursors WHERE app=?", arguments: [app]) ?? 0
      let rows = try String.fetchAll(db, sql: "SELECT mutation FROM outbox WHERE app=? AND failure IS NULL AND acknowledged_seq IS NULL ORDER BY seq LIMIT 10", arguments: [app])
      var mutations: [DocumentMutation] = []
      var bytes = 128
      for row in rows {
        if bytes + row.utf8.count > 48000 { break }
        bytes += row.utf8.count + 1
        mutations.append(try JSONDecoder().decode(DocumentMutation.self, from: Data(row.utf8)))
      }
      return DocumentSyncRequest(cursor: cursor, mutations: mutations)
    }
  }

  func apply(app: String, reply: DocumentSyncReply) throws -> Set<String> {
    try queue.write { db in
      var touched: Set<String> = []
      for ack in reply.acks {
        if ack.status == "accepted" {
          guard let seq = ack.seq else { throw DocumentError.invalid("Server omitted an accepted mutation's revision") }
          try db.execute(sql: "UPDATE outbox SET acknowledged_seq=? WHERE app=? AND id=?", arguments: [seq, app, ack.id])
        } else {
          try db.execute(sql: "UPDATE outbox SET failure=? WHERE app=? AND id=?", arguments: [ack.status, app, ack.id])
        }
      }
      for change in reply.changes {
        try db.execute(sql: """
          INSERT INTO documents(app,collection,id,confirmed,revision,deleted) VALUES (?,?,?,?,?,?)
          ON CONFLICT(app,collection,id) DO UPDATE SET confirmed=excluded.confirmed, revision=excluded.revision, deleted=excluded.deleted
          """, arguments: [app, change.collection, change.id, try change.data.map { try Self.encoded($0) }, change.revision, change.deleted])
        touched.insert(change.collection)
      }
      let pending = try Row.fetchAll(db, sql: "SELECT collection,document_id FROM outbox WHERE app=?", arguments: [app])
      try db.execute(sql: "DELETE FROM outbox WHERE app=? AND acknowledged_seq <= ?", arguments: [app, reply.cursor])
      try db.execute(sql: "INSERT INTO cursors(app,seq) VALUES (?,?) ON CONFLICT(app) DO UPDATE SET seq=excluded.seq", arguments: [app, reply.cursor])
      var keys = Set(reply.changes.map { Key(collection: $0.collection, id: $0.id) })
      for row in pending { keys.insert(Key(collection: row["collection"], id: row["document_id"])) }
      for key in keys {
        try Self.rebuild(db, app: app, collection: key.collection, id: key.id)
        touched.insert(key.collection)
      }
      return touched
    }
  }

  private struct Key: Hashable { let collection: String; let id: String }

  func status(app: String, syncing: Bool = false, error: String? = nil) throws -> DocumentSyncStatus {
    try queue.read { db in
      let pending = try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE app=? AND failure IS NULL", arguments: [app]) ?? 0
      let failed = try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE app=? AND failure IS NOT NULL", arguments: [app]) ?? 0
      return DocumentSyncStatus(pending: pending, failed: failed, syncing: syncing, error: error)
    }
  }

  func discardFailure(app: String, id: String) throws -> String? {
    try queue.write { db in
      try String.fetchOne(db, sql: "DELETE FROM outbox WHERE app=? AND id=? AND failure IS NOT NULL RETURNING collection", arguments: [app, id])
    }
  }

  func failures(app: String) throws -> [DocumentSyncFailure] {
    try queue.read { db in
      try Row.fetchAll(db, sql: "SELECT mutation,failure FROM outbox WHERE app=? AND failure IS NOT NULL ORDER BY seq", arguments: [app]).map { row in
        DocumentSyncFailure(mutation: try JSONDecoder().decode(DocumentMutation.self, from: Data((row["mutation"] as String).utf8)), reason: row["failure"])
      }
    }
  }
}
