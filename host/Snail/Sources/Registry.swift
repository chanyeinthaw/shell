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
    case let .hostTooOld(required): "App needs Snail API \(required), this host has \(hostApiVersion)"
    }
  }
}

/// Installed mini apps and their bundles under Application Support/Snail:
///
///     registry.json     [InstalledApp]
///     apps/<id>/        unpacked bundle served at miniapp://<id>/
///     staging/          bundles being unpacked, swapped into apps/ once valid
@Observable final class Registry {
  private(set) var apps: [InstalledApp] = []

  private let root = URL.applicationSupportDirectory.appending(path: "Snail")
  private var indexURL: URL { root.appending(path: "registry.json") }

  init() {
    guard let data = try? Data(contentsOf: indexURL) else { return }
    do { apps = try JSONDecoder().decode([InstalledApp].self, from: data) }
    catch { print("Snail: unreadable registry.json, starting empty: \(error)") }
  }

  func app(_ id: String) -> InstalledApp? { apps.first { $0.id == id } }

  func bundleDir(for id: String) -> URL { root.appending(path: "apps/\(id)") }

  @discardableResult
  func install(from manifestURL: URL) async throws -> InstalledApp {
    try await install(Self.fetchManifest(manifestURL), from: manifestURL)
  }

  /// Installs a manifest already fetched with `fetchManifest`, e.g. after previewing it.
  @discardableResult
  func install(_ remote: Manifest, from manifestURL: URL) async throws -> InstalledApp {
    try await download(remote, manifestURL: manifestURL)
  }

  /// Installs a newer version if the manifest URL advertises one. Returns whether it did.
  func update(_ app: InstalledApp) async throws -> Bool {
    guard let manifestURL = app.manifestURL else { return false }
    let remote = try await Self.fetchManifest(manifestURL)
    guard remote.version.compare(app.manifest.version, options: .numeric) == .orderedDescending else { return false }
    try await download(remote, manifestURL: manifestURL)
    return true
  }

  /// Installs a zip shipped inside the host (debug seeds). Skips it when the installed copy is identical.
  func installLocal(zip: URL) async throws {
    let data = try Data(contentsOf: zip)
    let sha = Self.sha256(data)
    let (dir, manifest) = try await Self.unpack(data, into: root.appending(path: "staging"))
    guard app(manifest.id)?.sha256 != sha else { return try FileManager.default.removeItem(at: dir) }
    try commit(staged: dir, manifest: manifest, manifestURL: nil, sha256: sha)
  }

  func uninstall(_ app: InstalledApp) async {
    try? FileManager.default.removeItem(at: bundleDir(for: app.id))
    // Clear the store rather than delete it: WKWebsiteDataStore.remove(forIdentifier:) crashes inside
    // WebKit (null RunLoop in removeDataStoreWithIdentifierImpl) on iOS 27. An empty store is harmless.
    let store = WKWebsiteDataStore(forIdentifier: app.dataStoreID)
    await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    Keychain.delete(service: "snail.\(app.id)", key: nil)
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
    let data = try await Self.get(bundleURL)
    let sha = Self.sha256(data)
    if let expected = remote.sha256, expected.lowercased() != sha { throw InstallError.checksumMismatch }

    let (dir, inner) = try await Self.unpack(data, into: root.appending(path: "staging"))
    guard inner.id == remote.id, inner.version == remote.version else {
      try? FileManager.default.removeItem(at: dir)
      throw InstallError.invalidManifest("bundle is \(inner.id)@\(inner.version), manifest says \(remote.id)@\(remote.version)")
    }
    return try commit(staged: dir, manifest: inner, manifestURL: manifestURL, sha256: sha)
  }

  /// Swaps the staged bundle into place and records it. Keeps the data store of an existing install.
  @discardableResult
  private func commit(staged: URL, manifest: Manifest, manifestURL: URL?, sha256: String) throws -> InstalledApp {
    let fm = FileManager.default
    let dest = bundleDir(for: manifest.id)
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
    return record
  }

  private func save() {
    do {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try JSONEncoder().encode(apps).write(to: indexURL, options: .atomic)
    } catch {
      print("Snail: failed to save registry: \(error)")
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
