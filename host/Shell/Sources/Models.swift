import Foundation

/// `manifest.json`, both at the install URL and at the root of the bundle zip.
/// `bundle` and `sha256` are only required in the remote copy.
nonisolated struct Manifest: Codable, Hashable, Sendable {
  var id: String
  var name: String
  var version: String
  /// Path inside the bundle.
  var icon: String?
  /// Path inside the bundle. Defaults to `index.html`.
  var entry: String?
  /// Zip URL, absolute or relative to the manifest URL.
  var bundle: String?
  var sha256: String?
  var minHostApi: Int?
  /// Draw a hairline around the icon, for icons that blend into the background (e.g. white ones).
  var iconBorder: Bool?
  /// Keep the session when returning home. Defaults to false.
  var runsInBackground: Bool?

  var entryPath: String { entry ?? "index.html" }

  /// Ids become the `miniapp://<id>` origin host, so they must be valid hostnames.
  var hasValidID: Bool {
    id.wholeMatch(of: /[a-z0-9]+(?:[.-][a-z0-9]+)*/) != nil
  }
}

nonisolated struct InstalledApp: Codable, Hashable, Identifiable, Sendable {
  var manifest: Manifest
  /// Where updates come from. `nil` for debug seeds.
  var manifestURL: URL?
  /// Digest of the installed zip.
  var sha256: String
  /// Identifier of the app's isolated `WKWebsiteDataStore`.
  var dataStoreID: UUID

  var id: String { manifest.id }
}

/// Bridge version reported to apps and compared against `minHostApi`; older hosts refuse newer apps.
/// 4: local document storage and sync.
/// 5: atomic `storage.batch` with revisions, speech (`speech.*`, `speech.models.*`), Live Activities (`activities.*`).
/// 1: original bridge. 2: embedded camera (`camera.*`). 3: Shell identity (`auth.user`, `auth.getToken`).
nonisolated let hostApiVersion = 5
