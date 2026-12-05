import Foundation

/// JSON documents cross both the WebKit bridge and the sync protocol without losing null values.
nonisolated enum DocumentValue: Codable, Equatable, Sendable {
  case null, bool(Bool), number(Double), string(String), array([DocumentValue]), object([String: DocumentValue])

  init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() { self = .null }
    else if let v = try? c.decode(Bool.self) { self = .bool(v) }
    else if let v = try? c.decode(Double.self) { self = .number(v) }
    else if let v = try? c.decode(String.self) { self = .string(v) }
    else if let v = try? c.decode([DocumentValue].self) { self = .array(v) }
    else { self = .object(try c.decode([String: DocumentValue].self)) }
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .null: try c.encodeNil()
    case let .bool(v): try c.encode(v)
    case let .number(v): try c.encode(v)
    case let .string(v): try c.encode(v)
    case let .array(v): try c.encode(v)
    case let .object(v): try c.encode(v)
    }
  }
}

/// One ordered document mutation inside an atomic batch.
nonisolated struct DocumentMutation: Codable, Sendable {
  enum Operation: String, Codable, Sendable { case insert, update, delete }
  let collection: String
  let documentId: String
  let operation: Operation
  let baseRevision: Int
  let expectedRevision: Int?
  var value: [String: DocumentValue]?
  var set: [String: DocumentValue]?
  var unset: [String]?
}

/// The unit Shell uploads, the server applies atomically, and other devices pull without splitting.
nonisolated struct DocumentBatch: Codable, Sendable {
  let id: String
  let mutations: [DocumentMutation]
}

/// One mutation supplied over the bridge. Singles are converted to batches of one.
nonisolated struct DocumentWrite: Decodable, Sendable {
  let collection: String
  let id: String
  var operation: DocumentMutation.Operation?
  var value: [String: DocumentValue]?
  var set: [String: DocumentValue]?
  var unset: [String]?
  var expectedRevision: Int?
}

nonisolated struct DocumentBatchWrite: Decodable, Sendable {
  let mutations: [DocumentWrite]
}

nonisolated struct DocumentQuery: Decodable, Sendable {
  struct Filter: Decodable, Sendable { let field: String; let op: String; let value: DocumentValue }
  struct Order: Decodable, Sendable { let field: String; let direction: String }
  struct Search: Decodable, Sendable { let text: String; let fields: [String] }
  let collection: String
  var whereFilters: [Filter]?
  var orderBy: Order?
  var search: Search?
  var limit: Int?
  var cursor: String?
  enum CodingKeys: String, CodingKey { case collection, whereFilters = "where", orderBy, search, limit, cursor }
}

/// A document plus the confirmed server revision apps can use for checked writes.
nonisolated struct DocumentEntry: Codable, Sendable {
  let id: String
  let value: [String: DocumentValue]
  let revision: Int
}

nonisolated struct DocumentPage: Encodable, Sendable {
  let documents: [DocumentEntry]
  let cursor: String?
}

nonisolated struct DocumentSyncRequest: Encodable, Sendable {
  let cursor: Int
  let batches: [DocumentBatch]
}

nonisolated struct DocumentConflict: Codable, Sendable {
  let collection: String
  let documentId: String
  let reason: String
  let expectedRevision: Int?
  let actualRevision: Int
  let deleted: Bool
}

nonisolated struct DocumentSyncReply: Decodable, Sendable {
  struct Ack: Decodable, Sendable {
    let id: String
    let status: String
    let stale: Int
    let seq: Int?
    let conflict: DocumentConflict?
  }
  struct Change: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
      let collection: String
      let id: String
      let data: [String: DocumentValue]?
      let revision: Int
      let deleted: Bool
    }
    let seq: Int
    let batchId: String
    let documents: [Entry]
  }
  let acks: [Ack]
  let changes: [Change]
  let cursor: Int
  let hasMore: Bool
}

nonisolated struct DocumentSyncStatus: Encodable {
  let pending: Int
  let failed: Int
  let syncing: Bool
  let error: String?
}

/// Outcome of one sync drain, reported to Shell's UI.
enum DocumentSyncActivity {
  case started, succeeded, cancelled
  case failed(String)
}

nonisolated struct DocumentSyncFailure: Encodable {
  let batch: DocumentBatch
  let reason: String
  let conflict: DocumentConflict?
}

nonisolated enum DocumentError: LocalizedError {
  case invalid(String), missing, exists, tooLarge
  var errorDescription: String? {
    switch self {
    case let .invalid(message): message
    case .missing: "Document doesn't exist"
    case .exists: "Document already exists or was deleted; use a new ID"
    case .tooLarge: "Documents must fit within 16 KiB"
    }
  }
}
