import SwiftUI
import UserNotifications

@main
struct SnailApp: App {
  @UIApplicationDelegateAdaptor private var delegate: AppDelegate
  @State private var model = AppModel.shared
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      HomeView()
        .environment(model)
        .tint(.primary)
        .onOpenURL { model.handle(url: $0) }
        .task { await model.installSeeds() }
        .onChange(of: scenePhase) {
          guard scenePhase != .inactive else { return }
          model.setForeground(scenePhase == .active)
        }
    }
  }
}

/// Owns running mini apps and routes deep links and notification taps to them.
@Observable final class AppModel {
  static let shared = AppModel()

  let registry = Registry()
  private(set) var sessions: [String: MiniAppSession] = [:]
  var active: MiniAppSession?
  private var foreground = true
  var error: String?
  /// Non-error feedback, e.g. update results.
  var notice: String?

  init() {
    registry.onAppWillChange = { [weak self] id in self?.close(id) }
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
  }

  func setForeground(_ foreground: Bool) {
    self.foreground = foreground
    active?.setForeground(foreground)
  }

  /// A manifest that can't be fetched alerts; after that, progress and failures show on the app's tile.
  func install(from url: URL) async {
    let manifest: Manifest
    do { manifest = try await Registry.fetchManifest(url) }
    catch { return self.error = error.localizedDescription }
    _ = try? await registry.install(manifest, from: url)
  }

  /// `snail://open/<appId>/<path>` and `snail://install?url=<manifest>`.
  func handle(url: URL) {
    guard url.scheme == "snail" else { return }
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
