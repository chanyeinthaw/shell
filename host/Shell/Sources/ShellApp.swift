import CoreText
import AuthenticationServices
import SwiftUI
import UserNotifications

@main
struct ShellApp: App {
  /// Debug builds launched with `-ShellSkipSignIn` open home as a guest, for simulator screenshots
  /// (the simulator can't complete a passkey sign-in).
  #if DEBUG
  static let skipSignIn = ProcessInfo.processInfo.arguments.contains("-ShellSkipSignIn")
  #else
  static let skipSignIn = false
  #endif

  @UIApplicationDelegateAdaptor private var delegate: AppDelegate
  @State private var model = AppModel.shared
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      Group {
        if model.identity.user == nil && !Self.skipSignIn {
          SignInView()
        } else {
          HomeView()
            .task {
              await model.installSeeds()
              await model.syncAll()
            }
        }
      }
      .environment(model)
      .tint(.primary)
      .onOpenURL { model.handle(url: $0) }
      .onChange(of: scenePhase) {
        guard scenePhase != .inactive else { return }
        model.setForeground(scenePhase == .active)
        // Keeps the library in step with other installations without a manual sync.
        if scenePhase == .active { Task { await model.syncAll() } }
      }
    }
  }
}

/// Owns running mini apps and routes deep links and notification taps to them.
@Observable final class AppModel {
  static let shared = AppModel()

  private(set) var registry: Registry
  let identity: Identity
  private(set) var syncingLibrary = false
  private(set) var sessions: [String: MiniAppSession] = [:]
  var active: MiniAppSession?
  private var foreground = true
  @ObservationIgnored private var documentSync: DocumentSync?
  var error: String?
  /// App-data sync, shown on the profile page and as a badge on the home avatar.
  private(set) var dataSyncing = false
  private(set) var lastDataSync: Date?
  private(set) var dataSyncError: String?

  init() {
    let identity = Identity()
    self.identity = identity
    registry = Registry(accountID: identity.user?.id)
    connectRegistry()
  }

  private func connectRegistry() {
    let registry = registry
    registry.onAppWillChange = { [weak self, weak registry] id in
      guard let self, self.registry === registry else { return }
      self.close(id)
    }
    registry.onInstall = { [weak self, weak registry] app in
      guard let self, self.registry === registry, self.identity.user?.id == registry?.accountID, self.identity.user != nil else { return }
      Task {
        do { try await self.identity.remember(app) }
        catch { self.error = "Couldn't save app to your library: \(error.localizedDescription)" }
      }
    }
  }

  /// Reuses an existing session; deep links deliver an `open` event without reloading it.
  func open(_ appID: String, path: String? = nil) {
    // An app that's downloading or installing can't be opened yet.
    guard registry.activities[appID] == nil else { return }
    guard let app = registry.app(appID) else { return error = "\(appID) isn't installed" }
    if active?.id != appID { dismiss() }
    let session: MiniAppSession
    if let running = sessions[appID] {
      session = running
      if let path { session.emit("open", ["path": path]) }
    } else {
      session = MiniAppSession(app: app, bundleDir: registry.bundleDir(for: app.id), path: path ?? "/")
      session.onClose = { [weak self] in self?.close(appID) }
      sessions[appID] = session
    }
    active = session
    session.camera.setVisible(true)
    session.setForeground(foreground)
  }

  /// Returns home, retaining the session only when its manifest opts in.
  func dismiss() {
    guard let session = active else { return }
    active = nil
    session.camera.setVisible(false)
    session.setForeground(false)
    if session.app.manifest.runsInBackground != true { close(session.id) }
  }

  /// Explicitly closes a running app, including one in the background.
  func close(_ appID: String) {
    guard let session = sessions.removeValue(forKey: appID) else { return }
    if active?.id == appID { active = nil }
    session.tearDown()
    Task { await ShellActivities.endAll(appID: appID) }
  }

  func setForeground(_ foreground: Bool) {
    self.foreground = foreground
    active?.setForeground(foreground)
    documentSync?.setForeground(foreground)
  }

  func signIn() async {
    error = nil
    do {
      let guestApps = registry.accountID == nil ? registry.apps : []
      try await identity.signIn()
      for id in Array(sessions.keys) { close(id) }
      documentSync?.stop()
      documentSync = nil
      registry = Registry(accountID: identity.user?.id)
      connectRegistry()
      for app in guestApps { try await identity.remember(app) }
      await syncAll()
    } catch let failure as ASWebAuthenticationSessionError where failure.code == .canceledLogin {
    } catch { self.error = error.localizedDescription }
  }

  func signOut() async {
    do {
      try await identity.signOut()
      for id in Array(sessions.keys) { close(id) }
      documentSync?.stop()
      documentSync = nil
      dataSyncing = false
      lastDataSync = nil
      dataSyncError = nil
      registry = Registry()
      connectRegistry()
    } catch { self.error = error.localizedDescription }
  }

  func storage() throws -> DocumentSync {
    guard let accountID = identity.user?.id else { throw Identity.Failure.signedOut }
    if let documentSync, documentSync.accountID == accountID { return documentSync }
    documentSync?.stop()
    let engine = try DocumentSync(accountID: accountID, identity: identity)
    engine.onChange = { [weak self] app, collection in self?.sessions[app]?.emit("storage.changed", ["collection": collection]) }
    engine.onStatus = { [weak self] app, status in self?.sessions[app]?.emit("storage.status", status) }
    engine.onActivity = { [weak self] activity in
      guard let self else { return }
      switch activity {
      case .started: dataSyncing = true
      case .cancelled: dataSyncing = false
      case .succeeded:
        dataSyncing = false
        lastDataSync = .now
        dataSyncError = nil
      case let .failed(message):
        dataSyncing = false
        dataSyncError = message
      }
    }
    documentSync = engine
    engine.setForeground(foreground)
    return engine
  }

  /// Pull-to-sync restores the app library and drains document changes; it never checks app versions.
  func syncAll() async {
    await restoreLibrary()
    guard identity.user != nil else { return }
    do {
      let engine = try storage()
      for app in registry.apps { try engine.register(app: app.id) }
      try await engine.sync()
    } catch is CancellationError {
    } catch { dataSyncError = error.localizedDescription }
  }

  /// Merge local installs into the account, then reinstall missing apps from their manifest URLs.
  func restoreLibrary() async {
    guard identity.user != nil, !syncingLibrary else { return }
    let registry = registry
    let accountID = identity.user?.id
    syncingLibrary = true
    defer { syncingLibrary = false }
    do {
      let saved = try await identity.library()
      for app in registry.apps where app.manifestURL != nil {
        guard identity.user?.id == accountID else { return }
        try await identity.remember(app)
      }
      var failures: [String] = []
      for app in saved where registry.app(app.id) == nil {
        guard identity.user?.id == accountID else { return }
        do {
          let manifest = try await Registry.fetchManifest(app.manifestURL)
          guard manifest.id == app.id else { throw InstallError.invalidManifest("App ID doesn't match your library") }
          try await registry.install(manifest, from: app.manifestURL)
        } catch { failures.append("\(app.id): \(error.localizedDescription)") }
      }
      if !failures.isEmpty { self.error = failures.joined(separator: "\n") }
    } catch { self.error = "Couldn't sync your app library: \(error.localizedDescription)" }
  }

  func remove(_ app: InstalledApp) async {
    let registry = registry
    do {
      if identity.user != nil { try await identity.forget(app.id) }
      await registry.uninstall(app)
    } catch { self.error = error.localizedDescription }
  }

  /// A manifest that can't be fetched alerts; after that, progress and failures show on the app's tile.
  func install(from url: URL) async {
    let manifest: Manifest
    do { manifest = try await Registry.fetchManifest(url) }
    catch { return self.error = error.localizedDescription }
    _ = try? await registry.install(manifest, from: url)
  }

  /// `shell://open/<appId>/<path>` and `shell://install?url=<manifest>`.
  func handle(url: URL) {
    guard url.scheme == "shell" else { return }
    switch url.host() {
    case "open":
      var parts = url.path(percentEncoded: false).split(separator: "/", maxSplits: 1).map(String.init)
      guard !parts.isEmpty else { return }
      let appID = parts.removeFirst()
      let query = url.query().map { "?\($0)" } ?? ""
      open(appID, path: "/" + (parts.first ?? "") + query)
    case "install":
      let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "url" }?.value
      guard let target, let manifestURL = URL(string: target) else { return }
      Task { await install(from: manifestURL) }
    default:
      break
    }
  }

  /// Debug builds install every zip in the bundled Seed folder (see `pnpm pack:app --seed`).
  func installSeeds() async {
    #if DEBUG
    let seeds = (try? FileManager.default.contentsOfDirectory(
      at: Bundle.main.resourceURL!.appending(path: "Seed"), includingPropertiesForKeys: nil
    )) ?? []
    for zip in seeds where zip.pathExtension == "zip" {
      do { try await registry.installLocal(zip: zip) }
      catch { self.error = "Seed \(zip.lastPathComponent): \(error.localizedDescription)" }
    }
    #endif
  }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
  func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    SpeechEngines.all["supertonic"] = SupertonicEngine()
    Task { await ShellActivities.endStale() }
    // The Geist files mini apps get at /_shell/fonts are also used by native screens styled like @shell/ui.
    for name in ["Geist", "GeistMono"] {
      if let url = Bundle.main.resourceURL?.appending(path: "Runtime/fonts/\(name).woff2") {
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
      }
    }
    return true
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
    [.banner, .sound]
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
    let info = response.notification.request.content.userInfo
    guard let appID = info["appID"] as? String else { return }
    let path = info["path"] as? String ?? "/"
    await AppModel.shared.open(appID, path: path)
  }
}
