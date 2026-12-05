import SwiftUI
import UserNotifications

@main
struct SnailApp: App {
  @UIApplicationDelegateAdaptor private var delegate: AppDelegate
  @State private var model = AppModel.shared

  var body: some Scene {
    WindowGroup {
      HomeView()
        .environment(model)
        .tint(.primary)
        .onOpenURL { model.handle(url: $0) }
        .task { await model.installSeeds() }
    }
  }
}

/// Routes deep links and notification taps to mini apps and owns the one that's on screen.
@Observable final class AppModel {
  static let shared = AppModel()

  let registry = Registry()
  var active: MiniAppSession?
  var error: String?
  /// Non-error feedback, e.g. update results.
  var notice: String?

  /// Opens `appID` at `path`. If it's already on screen, the app gets an `open` event instead of a reload.
  func open(_ appID: String, path: String = "/") {
    if let active, active.app.id == appID {
      return active.emit("open", ["path": path])
    }
    // Like the Home Screen: an app that's downloading or installing can't be opened yet.
    guard registry.activities[appID] == nil else { return }
    guard let app = registry.app(appID) else { return error = "\(appID) isn't installed" }
    close()
    let session = MiniAppSession(app: app, bundleDir: registry.bundleDir(for: app.id), path: path)
    session.onClose = { [weak self] in self?.close() }
    active = session
  }

  func close() {
    active?.tearDown()
    active = nil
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
