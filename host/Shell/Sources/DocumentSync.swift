import Foundation
import Network

/// Account-owned sync continues after a mini app closes. iOS suspension leaves the outbox intact.
@MainActor final class DocumentSync {
  let accountID: String
  let database: DocumentDatabase
  var onChange: (String, String) -> Void = { _, _ in }
  var onStatus: (String, DocumentSyncStatus) -> Void = { _, _ in }
  /// Account-wide drain progress for Shell's own UI. Every drain reports `.started`, then one outcome.
  var onActivity: (DocumentSyncActivity) -> Void = { _ in }
  private let identity: Identity
  private let monitor = NWPathMonitor()
  private var ticker: Task<Void, Never>?
  private var inFlight: Task<Void, Error>?
  private var dirty = false
  private var foreground = false
  private var lastError: String?

  init(accountID: String, identity: Identity) throws {
    self.accountID = accountID
    self.identity = identity
    let root = URL.applicationSupportDirectory.appending(path: "Shell/users/\(accountID)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    database = try DocumentDatabase(path: root.appending(path: "documents.sqlite").path)
    monitor.pathUpdateHandler = { [weak self] path in
      guard path.status == .satisfied else { return }
      Task { @MainActor in self?.schedule() }
    }
    monitor.start(queue: DispatchQueue(label: "dev.chan.shell.storage-network"))
  }

  func stop() {
    foreground = false
    ticker?.cancel()
    ticker = nil
    inFlight?.cancel()
    monitor.cancel()
  }

  func setForeground(_ active: Bool) {
    foreground = active
    ticker?.cancel()
    ticker = nil
    if !active { inFlight?.cancel(); return }
    ticker = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        self.schedule()
        do { try await Task.sleep(for: .seconds(15)) } catch { return }
      }
    }
  }

  func changed(app: String, collection: String) {
    onChange(app, collection)
    publishStatus(app: app)
    schedule()
  }

  func register(app: String) throws {
    if try database.register(app: app) { schedule() }
  }

  func status(app: String) throws -> DocumentSyncStatus {
    try database.status(app: app, syncing: inFlight != nil, error: lastError)
  }

  private func publishStatus(app: String) {
    do { onStatus(app, try status(app: app)) }
    catch { lastError = error.localizedDescription }
  }

  private func schedule() {
    guard foreground else { return }
    dirty = true
    Task { [weak self] in
      do { try await self?.sync() }
      catch is CancellationError {}
      catch { self?.lastError = error.localizedDescription }
    }
  }

  /// Calls share one drain. New local writes during a request trigger another pass before it ends.
  func sync() async throws {
    dirty = true
    if let inFlight { return try await inFlight.value }
    let task = Task { [self] in
      onActivity(.started)
      defer {
        inFlight = nil
        if let apps = try? database.apps() { for app in apps { publishStatus(app: app) } }
      }
      do {
        repeat {
          dirty = false
          for app in try database.apps() {
            try Task.checkCancellation()
            publishStatus(app: app)
            while true {
              let database = database
              let request = try await Task.detached { try database.request(app: app) }.value
              let reply = try await identity.exchangeDocuments(appID: app, request: request, accountID: accountID)
              try Task.checkCancellation()
              let collections = try await Task.detached { try database.apply(app: app, reply: reply) }.value
              for collection in collections { onChange(app, collection) }
              let next = try database.request(app: app)
              if !reply.hasMore && next.batches.isEmpty { break }
            }
          }
        } while dirty
        lastError = nil
        onActivity(.succeeded)
      } catch {
        if Task.isCancelled || error is CancellationError {
          onActivity(.cancelled)
        } else {
          lastError = error.localizedDescription
          onActivity(.failed(error.localizedDescription))
        }
        throw error
      }
    }
    inFlight = task
    try await task.value
  }
}
