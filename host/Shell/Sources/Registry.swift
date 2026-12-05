import CryptoKit
import Foundation
import Observation
import UserNotifications
import WebKit
import ZIPFoundation

nonisolated enum InstallError: LocalizedError {
  case badStatus(Int, URL)
  case invalidManifest(String)
  case checksumMismatch
  case hostTooOld(Int)

  var errorDescription: String? {
    switch self {
    case let .badStatus(code, url): "HTTP \(code) from \(url.absoluteString)"
    case let .invalidManifest(reason): "Invalid manifest: \(reason)"
    case .checksumMismatch: "Bundle checksum doesn't match the manifest"
    case let .hostTooOld(required): "App needs Shell API \(required), this host has \(hostApiVersion)"
    }
  }
}

/// Installed mini apps and their bundles under Application Support/Shell:
///
///     registry.json     [InstalledApp]
///     apps/<id>/        unpacked bundle served at miniapp://<id>/
///     staging/          bundles being unpacked, swapped into apps/ once valid
@Observable final class Registry {
  private(set) var apps: [InstalledApp] = []
  /// Releases any running session before its bundle is replaced or removed.
  @ObservationIgnored var onAppWillChange: ((String) -> Void)?
  @ObservationIgnored var onInstall: ((InstalledApp) -> Void)?

  /// Installs and updates in flight, keyed by app id. Home screen tiles render these.
  private(set) var activities: [String: Activity] = [:]
  /// Installs and updates that failed, keyed by app id, until retried or dismissed.
  private(set) var failures: [String: Failure] = [:]
  @ObservationIgnored private var tasks: [String: Task<InstalledApp, any Error>] = [:]

  nonisolated enum Phase: Equatable, Sendable {
    case waiting
    /// Fraction downloaded, or `nil` when the server sends no length.
    case downloading(Double?)
    case installing
  }

  /// What a tile needs while an app downloads: enough to draw it before it's installed.
  nonisolated struct Activity: Equatable, Sendable {
    var manifest: Manifest
    var manifestURL: URL
    var phase: Phase
    /// Release folders ship the icon next to manifest.json, so it resolves against the manifest URL.
    var iconURL: URL? { manifest.icon.flatMap { URL(string: $0, relativeTo: manifestURL)?.absoluteURL } }
  }

  nonisolated struct Failure: Equatable, Sendable {
    var manifest: Manifest
    var manifestURL: URL
    var reason: String
    var iconURL: URL? { manifest.icon.flatMap { URL(string: $0, relativeTo: manifestURL)?.absoluteURL } }
  }

  let accountID: String?
  private let root: URL
  private var indexURL: URL { root.appending(path: "registry.json") }

  init(accountID: String? = nil) {
    self.accountID = accountID
    root = URL.applicationSupportDirectory.appending(path: "Shell").appending(path: accountID.map { "users/\($0)" } ?? "guest")
    guard let data = try? Data(contentsOf: indexURL) else { return }
    do { apps = try JSONDecoder().decode([InstalledApp].self, from: data) }
    catch { print("Shell: unreadable registry.json, starting empty: \(error)") }
  }

  func app(_ id: String) -> InstalledApp? { apps.first { $0.id == id } }

  func bundleDir(for id: String) -> URL { root.appending(path: "apps/\(id)") }

  @discardableResult
  func install(from manifestURL: URL) async throws -> InstalledApp {
    try await install(Self.fetchManifest(manifestURL), from: manifestURL)
  }

  /// Installs a manifest already fetched with `fetchManifest`, e.g. after previewing it.
  /// Shows on the app's tile while it runs; joins an install of the same app already in flight.
  /// Throws `CancellationError` when cancelled from the tile.
  @discardableResult
  func install(_ remote: Manifest, from manifestURL: URL) async throws -> InstalledApp {
    if let running = tasks[remote.id] { return try await running.value }
    failures[remote.id] = nil
    activities[remote.id] = Activity(manifest: remote, manifestURL: manifestURL, phase: .waiting)
    let task = Task { try await download(remote, manifestURL: manifestURL) }
    tasks[remote.id] = task
    defer {
      tasks[remote.id] = nil
      activities[remote.id] = nil
    }
    do {
      return try await task.value
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      failures[remote.id] = Failure(manifest: remote, manifestURL: manifestURL, reason: error.localizedDescription)
      throw error
    }
  }

  /// Installs a newer version if the manifest URL advertises one. Returns whether it did.
  func update(_ app: InstalledApp) async throws -> Bool {
    guard let manifestURL = app.manifestURL else { return false }
    let remote = try await Self.fetchManifest(manifestURL)
    guard remote.version.compare(app.manifest.version, options: .numeric) == .orderedDescending else { return false }
    try await install(remote, from: manifestURL)
    return true
  }

  /// Stops an install or update; the installed version, if any, stays as it was.
  func cancel(_ id: String) {
    tasks[id]?.cancel()
  }

  func retry(_ id: String) async throws {
    guard let failure = failures[id] else { return }
    try await install(failure.manifest, from: failure.manifestURL)
  }

  func dismissFailure(_ id: String) {
    failures[id] = nil
  }

  /// Installs a zip shipped inside the host (debug seeds). Skips it when the installed copy is identical.
  func installLocal(zip: URL) async throws {
    let data = try Data(contentsOf: zip)
    let sha = Self.sha256(data)
    let (dir, manifest) = try await Self.unpack(data, into: root.appending(path: "staging"))
    guard app(manifest.id)?.sha256 != sha else { return try FileManager.default.removeItem(at: dir) }
    try commit(staged: dir, manifest: manifest, manifestURL: nil, sha256: sha)
  }

  /// Bytes used by the app's unpacked bundle.
  func bundleSize(_ app: InstalledApp) -> Int64 { Self.directorySize(bundleDir(for: app.id)) }

  /// Bytes used by the app's web data (local storage, IndexedDB, caches). WebKit keeps each
  /// identified store at Library/WebKit/<host bundle id>/WebsiteDataStore/<id>.
  func dataSize(_ app: InstalledApp) -> Int64 {
    guard let host = Bundle.main.bundleIdentifier else { return 0 }
    return Self.directorySize(URL.libraryDirectory.appending(path: "WebKit/\(host)/WebsiteDataStore/\(app.dataStoreID.uuidString.lowercased())"))
  }

  /// Deletes the app's web data and Keychain items but keeps it installed.
  func clearData(_ app: InstalledApp) async {
    onAppWillChange?(app.id)
    await WKWebsiteDataStore(forIdentifier: app.dataStoreID)
      .removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    Keychain.delete(service: "shell.\(app.dataStoreID.uuidString).\(app.id)", key: nil)
  }

  private nonisolated static func directorySize(_ url: URL) -> Int64 {
    let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
    var total: Int64 = 0
    while let file = files?.nextObject() as? URL {
      total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
    }
    return total
  }

  func uninstall(_ app: InstalledApp) async {
    onAppWillChange?(app.id)
    await ShellActivities.endAll(appID: app.id)
    try? FileManager.default.removeItem(at: bundleDir(for: app.id))
    // Clear the store rather than delete it: WKWebsiteDataStore.remove(forIdentifier:) crashes inside
    // WebKit (null RunLoop in removeDataStoreWithIdentifierImpl) on iOS 27. An empty store is harmless.
    let store = WKWebsiteDataStore(forIdentifier: app.dataStoreID)
    await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    Keychain.delete(service: "shell.\(app.dataStoreID.uuidString).\(app.id)", key: nil)
    let center = UNUserNotificationCenter.current()
    let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("\(app.id):") }
    center.removePendingNotificationRequests(withIdentifiers: pending)
    apps.removeAll { $0.id == app.id }
    save()
  }

  // MARK: - Install pipeline

  @discardableResult
  private func download(_ remote: Manifest, manifestURL: URL) async throws -> InstalledApp {
    guard let bundle = remote.bundle, let bundleURL = URL(string: bundle, relativeTo: manifestURL)?.absoluteURL else {
      throw InstallError.invalidManifest("missing bundle URL")
    }
    let data = try await Self.get(bundleURL) { [weak self] fraction in
      self?.activities[remote.id]?.phase = .downloading(fraction)
    }
    activities[remote.id]?.phase = .installing
    try Task.checkCancellation()
    let sha = Self.sha256(data)
    if let expected = remote.sha256, expected.lowercased() != sha { throw InstallError.checksumMismatch }

    let (dir, inner) = try await Self.unpack(data, into: root.appending(path: "staging"))
    guard inner.id == remote.id, inner.version == remote.version else {
      try? FileManager.default.removeItem(at: dir)
      throw InstallError.invalidManifest("bundle is \(inner.id)@\(inner.version), manifest says \(remote.id)@\(remote.version)")
    }
    // Last chance to cancel; past this point the swap is quick and not interruptible.
    if Task.isCancelled {
      try? FileManager.default.removeItem(at: dir)
      throw CancellationError()
    }
    return try commit(staged: dir, manifest: inner, manifestURL: manifestURL, sha256: sha)
  }

  /// Swaps the staged bundle into place and records it. Keeps the data store of an existing install.
  @discardableResult
  private func commit(staged: URL, manifest: Manifest, manifestURL: URL?, sha256: String) throws -> InstalledApp {
    let fm = FileManager.default
    let dest = bundleDir(for: manifest.id)
    onAppWillChange?(manifest.id)
    if fm.fileExists(atPath: dest.path) {
      _ = try fm.replaceItemAt(dest, withItemAt: staged)
    } else {
      try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
      try fm.moveItem(at: staged, to: dest)
    }

    let existing = app(manifest.id)
    let record = InstalledApp(
      manifest: manifest,
      manifestURL: manifestURL ?? existing?.manifestURL,
      sha256: sha256,
      dataStoreID: existing?.dataStoreID ?? UUID()
    )
    if let index = apps.firstIndex(where: { $0.id == manifest.id }) { apps[index] = record } else { apps.append(record) }
    save()
    onInstall?(record)
    return record
  }

  private func save() {
    do {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try JSONEncoder().encode(apps).write(to: indexURL, options: .atomic)
    } catch {
      print("Shell: failed to save registry: \(error)")
    }
  }

  static func fetchManifest(_ url: URL) async throws -> Manifest {
    let manifest = try JSONDecoder().decode(Manifest.self, from: try await get(url))
    try validate(manifest)
    return manifest
  }

  private nonisolated static func validate(_ manifest: Manifest) throws {
    guard manifest.hasValidID else { throw InstallError.invalidManifest("id \"\(manifest.id)\" must be lowercase letters, digits, dots and dashes") }
    guard !manifest.version.isEmpty else { throw InstallError.invalidManifest("missing version") }
    if let required = manifest.minHostApi, required > hostApiVersion { throw InstallError.hostTooOld(required) }
  }

  private static func get(_ url: URL) async throws -> Data {
    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 200
    guard (200..<300).contains(status) else { throw InstallError.badStatus(status, url) }
    return data
  }

  /// Streams `url` off the main actor, reporting the fraction received (or `nil` without a
  /// Content-Length) about every 1%. Cancelling the calling task cancels the request.
  @concurrent private nonisolated static func get(_ url: URL, progress: @escaping @MainActor @Sendable (Double?) -> Void) async throws -> Data {
    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let (bytes, response) = try await URLSession.shared.bytes(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 200
    guard (200..<300).contains(status) else { throw InstallError.badStatus(status, url) }

    let expected = response.expectedContentLength > 0 ? Int(response.expectedContentLength) : nil
    await progress(expected == nil ? nil : 0)
    var data = Data()
    if let expected { data.reserveCapacity(expected) }
    let step = max((expected ?? 0) / 100, 16 * 1024)
    var nextReport = step
    for try await byte in bytes {
      data.append(byte)
      if let expected, data.count >= nextReport {
        nextReport += step
        await progress(min(Double(data.count) / Double(expected), 1))
      }
    }
    return data
  }

  /// Unzips off the main actor into a fresh staging directory and reads its manifest.
  @concurrent private nonisolated static func unpack(_ data: Data, into staging: URL) async throws -> (URL, Manifest) {
    let fm = FileManager.default
    let dir = staging.appending(path: UUID().uuidString)
    let zip = fm.temporaryDirectory.appending(path: "\(UUID().uuidString).zip")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    try data.write(to: zip)
    defer { try? fm.removeItem(at: zip) }
    do {
      try fm.unzipItem(at: zip, to: dir)
      let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: dir.appending(path: "manifest.json")))
      try validate(manifest)
      return (dir, manifest)
    } catch {
      try? fm.removeItem(at: dir)
      throw error
    }
  }

  private nonisolated static func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
