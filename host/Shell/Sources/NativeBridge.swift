import AVFoundation
import LocalAuthentication
import UIKit
import UserNotifications
import VisionKit
import WebKit

/// Handles `window.webkit.messageHandlers.shell.postMessage({ method, params })`.
/// Method names and payloads mirror `BridgeMethods` in packages/sdk/src/index.ts.
final class NativeBridge: NSObject, WKScriptMessageHandlerWithReply {
  private weak var session: MiniAppSession?
  /// Cookie-less session so `net.fetch` can't share state between apps.
  private let urlSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    return URLSession(configuration: config)
  }()

  init(session: MiniAppSession) {
    self.session = session
  }

  struct Failure: Error {
    enum Code: String { case cancelled, unavailable, denied, failed }
    let code: Code
    let message: String
  }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
    guard let body = message.body as? [String: Any], let method = body["method"] as? String, let session else {
      return (nil, Self.encode(Failure(code: .failed, message: "Malformed bridge message")))
    }
    do {
      let params = try JSONSerialization.data(withJSONObject: body["params"] ?? [String: Any]())
      return (try await handle(method, Params(data: params), session), nil)
    } catch Identity.Failure.signedOut {
      return (nil, Self.encode(Failure(code: .denied, message: "Sign in to Shell")))
    } catch let failure as Failure {
      return (nil, Self.encode(failure))
    } catch {
      return (nil, Self.encode(Failure(code: .failed, message: error.localizedDescription)))
    }
  }

  /// Decodes a method's params on demand.
  struct Params {
    let data: Data
    func decode<T: Decodable>(_: T.Type = T.self) throws -> T {
      do { return try JSONDecoder().decode(T.self, from: data) }
      catch { throw Failure(code: .failed, message: "Invalid params: \(error)") }
    }
  }

  private static func documentReply(_ value: some Encodable) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed])
  }

  private func handle(_ method: String, _ params: Params, _ session: MiniAppSession) async throws -> Any? {
    let appID = session.app.id
    switch method {
    case "storage.get", "storage.query", "storage.batch", "storage.insert", "storage.update", "storage.delete", "storage.sync", "storage.status", "storage.failures", "storage.discardFailure":
      let engine = try AppModel.shared.storage()
      try engine.register(app: appID)
      let database = engine.database
      switch method {
      case "storage.get":
        let p: DocumentWrite = try params.decode()
        let value = try await Task.detached { try database.get(app: appID, collection: p.collection, id: p.id) }.value
        return try Self.documentReply(value)
      case "storage.query":
        let p: DocumentQuery = try params.decode()
        let page = try await Task.detached { try database.query(app: appID, request: p) }.value
        return try Self.documentReply(page)
      case "storage.batch":
        let p: DocumentBatchWrite = try params.decode()
        try await Task.detached { try database.batch(app: appID, writes: p.mutations) }.value
        for collection in Set(p.mutations.map(\.collection)) { engine.changed(app: appID, collection: collection) }
        return nil
      case "storage.insert", "storage.update", "storage.delete":
        var p: DocumentWrite = try params.decode()
        p.operation = method == "storage.insert" ? .insert : method == "storage.update" ? .update : .delete
        let write = p
        try await Task.detached { try database.batch(app: appID, writes: [write]) }.value
        engine.changed(app: appID, collection: write.collection)
        return nil
      case "storage.sync":
        try await engine.sync()
        return nil
      case "storage.discardFailure":
        struct P: Decodable { let id: String }
        for collection in try database.discardFailure(app: appID, id: params.decode(P.self).id) { engine.changed(app: appID, collection: collection) }
        return nil
      case "storage.status": return try Self.documentReply(engine.status(app: appID))
      default: return try Self.documentReply(engine.database.failures(app: appID))
      }

    case "ui.alert":
      let p: TitleMessage = try params.decode()
      await presentAlert(p.title, p.message, actions: [("OK", .default)])
      return nil

    case "ui.confirm":
      struct P: Decodable { var title: String; var message: String?; var destructive: Bool? }
      let p: P = try params.decode()
      let choice = await presentAlert(p.title, p.message, actions: [("Cancel", .cancel), ("OK", p.destructive == true ? .destructive : .default)])
      return choice == 1

    case "ui.prompt":
      struct P: Decodable { var title: String; var message: String?; var placeholder: String?; var secure: Bool? }
      let p: P = try params.decode()
      return await prompt(p.title, p.message, placeholder: p.placeholder, secure: p.secure == true) ?? NSNull()

    case "ui.actionSheet":
      struct P: Decodable { var title: String?; var actions: [String]; var destructive: String? }
      let p: P = try params.decode()
      let actions = p.actions.map { ($0, $0 == p.destructive ? UIAlertAction.Style.destructive : .default) } + [("Cancel", .cancel)]
      let choice = await presentAlert(p.title, nil, actions: actions, style: .actionSheet)
      return p.actions.indices.contains(choice) ? p.actions[choice] : NSNull()

    case "ui.toast":
      struct P: Decodable { var message: String; var kind: String? }
      let p: P = try params.decode()
      session.showToast(.init(message: p.message, kind: p.kind))
      return nil

    case "ui.share":
      struct P: Decodable { var url: String?; var text: String? }
      let p: P = try params.decode()
      let items: [Any] = [p.text as Any?, p.url.flatMap(URL.init(string:)) as Any?].compactMap { $0 }
      try await share(items)
      return nil

    case "haptics.impact":
      struct P: Decodable { var style: String }
      let style: UIImpactFeedbackGenerator.FeedbackStyle = switch try params.decode(P.self).style {
      case "heavy": .heavy
      case "medium": .medium
      default: .light
      }
      UIImpactFeedbackGenerator(style: style).impactOccurred()
      return nil

    case "haptics.notify":
      struct P: Decodable { var kind: String }
      let kind: UINotificationFeedbackGenerator.FeedbackType = switch try params.decode(P.self).kind {
      case "error": .error
      case "warning": .warning
      default: .success
      }
      UINotificationFeedbackGenerator().notificationOccurred(kind)
      return nil

    case "haptics.selection":
      UISelectionFeedbackGenerator().selectionChanged()
      return nil

    case "chrome.setTitle":
      struct P: Decodable { var title: String }
      session.title = try params.decode(P.self).title
      return nil

    case "app.info":
      return ["id": appID, "name": session.app.manifest.name, "version": session.app.manifest.version, "hostApi": hostApiVersion]

    case "app.close":
      session.onClose()
      return nil

    case "app.openURL":
      struct P: Decodable { var url: String }
      guard let url = URL(string: try params.decode(P.self).url) else { throw Failure(code: .failed, message: "Invalid URL") }
      guard await UIApplication.shared.open(url) else { throw Failure(code: .unavailable, message: "Nothing can open \(url)") }
      return nil

    case "secure.get":
      struct P: Decodable { var key: String }
      return try keychain { try Keychain.get(service: "shell.\(session.app.dataStoreID.uuidString).\(appID)", key: params.decode(P.self).key) } ?? NSNull()

    case "secure.set":
      struct P: Decodable { var key: String; var value: String }
      let p: P = try params.decode()
      try keychain { try Keychain.set(service: "shell.\(session.app.dataStoreID.uuidString).\(appID)", key: p.key, value: p.value) }
      return nil

    case "secure.delete":
      struct P: Decodable { var key: String }
      Keychain.delete(service: "shell.\(session.app.dataStoreID.uuidString).\(appID)", key: try params.decode(P.self).key)
      return nil

    case "net.fetch":
      return try await fetch(params.decode())

    case "scan.qr":
      return try await scanQR() ?? NSNull()

    case "auth.user":
      guard let user = AppModel.shared.identity.user else { return NSNull() }
      return ["id": user.id]

    case "auth.getToken":
      do {
        let result = try await AppModel.shared.identity.token(for: appID)
        return ["token": result.token, "expiresAt": result.expiresAt, "user": ["id": result.user.id]]
      } catch {
        throw Failure(code: .denied, message: error.localizedDescription)
      }

    case "auth.biometric":
      struct P: Decodable { var reason: String }
      return try await biometric(reason: params.decode(P.self).reason)

    case "notifications.schedule":
      struct P: Decodable { var id: String; var title: String; var body: String?; var at: Double; var path: String? }
      let p: P = try params.decode()
      try await schedule(appID: appID, id: p.id, title: p.title, body: p.body, at: Date(timeIntervalSince1970: p.at / 1000), path: p.path)
      return nil

    case "notifications.cancel":
      struct P: Decodable { var id: String }
      UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["\(appID):\(try params.decode(P.self).id)"])
      return nil

    case "camera.start":
      struct P: Decodable { var facing: String; var detect: [String]; var region: CSSRect? }
      let p: P = try params.decode()
      try await camera {
        try await session.camera.start(facing: Self.position(p.facing), detect: CaptureSession.types(p.detect), region: p.region?.cgRect)
      }
      return nil

    case "camera.stop":
      await session.camera.stop()
      return nil

    case "camera.capture":
      struct P: Decodable { var quality: Double }
      let quality = try params.decode(P.self).quality
      return try await camera { try await session.camera.capturePhoto(quality: quality) }

    case "camera.setFacing":
      struct P: Decodable { var facing: String }
      let facing = Self.position(try params.decode(P.self).facing)
      try await camera { try await session.camera.setFacing(facing) }
      return nil

    case "camera.setTorch":
      struct P: Decodable { var on: Bool }
      let on = try params.decode(P.self).on
      try await camera { try await session.camera.setTorch(on) }
      return nil

    case "camera.setZoom":
      struct P: Decodable { var factor: Double }
      let factor = try params.decode(P.self).factor
      try await camera { try await session.camera.setZoom(factor) }
      return nil

    case "camera.setRegion":
      struct P: Decodable { var region: CSSRect? }
      let region = try params.decode(P.self).region
      guard session.camera.isActive else { throw Failure(code: .failed, message: "Camera isn't started") }
      await session.camera.setRegion(region.map { $0.width <= 0 || $0.height <= 0 ? .paused : .rect($0.cgRect) } ?? .full)
      return nil

    case "speech.voices", "speech.speak", "speech.stop",
         "speech.queue.play", "speech.queue.pause", "speech.queue.resume", "speech.queue.stop",
         "speech.queue.next", "speech.queue.previous", "speech.queue.state":
      return try await handleSpeech(method, params, session)

    case "speech.models.status", "speech.models.install", "speech.models.cancel", "speech.models.remove":
      return try await handleSupertonic(method, params, session)

    case "activities.start", "activities.update", "activities.end", "activities.list":
      return try await handleActivities(method, params, session)

    default:
      throw Failure(code: .unavailable, message: "Unknown method \(method)")
    }
  }

  private struct TitleMessage: Decodable { var title: String; var message: String? }

  /// `Rect` from the SDK: CSS px relative to the viewport, which matches web view points.
  private struct CSSRect: Decodable {
    var x, y, width, height: Double
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
  }

  private static func position(_ facing: String) -> AVCaptureDevice.Position { facing == "front" ? .front : .back }

  /// Maps camera failures onto bridge error codes.
  private func camera<T>(_ body: () async throws -> T) async throws -> T {
    do { return try await body() }
    catch let failure as CameraController.Failure {
      throw switch failure {
      case .notStarted: Failure(code: .failed, message: "Camera isn't started")
      case .denied: Failure(code: .denied, message: "Camera access is off for Shell")
      case let .unavailable(message): Failure(code: .unavailable, message: message)
      case let .failed(message): Failure(code: .failed, message: message)
      }
    }
  }

  // MARK: - UI

  /// Presents an alert and resolves with the tapped action's index.
  @discardableResult
  private func presentAlert(_ title: String?, _ message: String?, actions: [(String, UIAlertAction.Style)], style: UIAlertController.Style = .alert) async -> Int {
    await withCheckedContinuation { continuation in
      let alert = UIAlertController(title: title, message: message, preferredStyle: style)
      for (index, (label, actionStyle)) in actions.enumerated() {
        alert.addAction(UIAlertAction(title: label, style: actionStyle) { _ in continuation.resume(returning: index) })
      }
      guard let session, session.presenter != nil else { return continuation.resume(returning: actions.count - 1) }
      session.present(alert)
    }
  }

  private func prompt(_ title: String, _ message: String?, placeholder: String?, secure: Bool) async -> String? {
    await withCheckedContinuation { continuation in
      let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
      alert.addTextField { field in
        field.placeholder = placeholder
        field.isSecureTextEntry = secure
      }
      alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in continuation.resume(returning: nil) })
      alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak alert] _ in
        continuation.resume(returning: alert?.textFields?.first?.text ?? "")
      })
      guard let session, session.presenter != nil else { return continuation.resume(returning: nil) }
      session.present(alert)
    }
  }

  private func share(_ items: [Any]) async throws {
    guard let session, session.presenter != nil else { throw Failure(code: .unavailable, message: "No window") }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
      sheet.completionWithItemsHandler = { _, _, _, _ in continuation.resume() }
      session.present(sheet)
    }
  }

  // MARK: - Device

  private func keychain<T>(_ body: () throws -> T) throws -> T {
    do { return try body() }
    catch let error as Keychain.Failure { throw Failure(code: .failed, message: "Keychain error \(error.status)") }
  }

  private struct WireRequest: Decodable {
    var url: String
    var method: String
    var headers: [String: String]
    var body: String?
  }

  private func fetch(_ wire: WireRequest) async throws -> [String: Any] {
    guard let url = URL(string: wire.url) else { throw Failure(code: .failed, message: "Invalid URL") }
    var request = URLRequest(url: url)
    request.httpMethod = wire.method
    request.allHTTPHeaderFields = wire.headers
    request.httpBody = wire.body.flatMap { Data(base64Encoded: $0) }
    let (data, response) = try await urlSession.data(for: request)
    let http = response as? HTTPURLResponse
    let status = http?.statusCode ?? 200
    return [
      "url": response.url?.absoluteString ?? wire.url,
      "status": status,
      "statusText": HTTPURLResponse.localizedString(forStatusCode: status),
      "headers": (http?.allHeaderFields ?? [:]).reduce(into: [String: String]()) { $0["\($1.key)".lowercased()] = "\($1.value)" },
      "body": data.base64EncodedString(),
    ]
  }

  private func scanQR() async throws -> String? {
    guard DataScannerViewController.isSupported else { throw Failure(code: .unavailable, message: "QR scanning isn't supported on this device") }
    guard DataScannerViewController.isAvailable else { throw Failure(code: .denied, message: "Camera access is off for Shell") }
    guard let session, session.presenter != nil else { throw Failure(code: .unavailable, message: "No window") }
    return await QRScanner.scan(in: session)
  }

  private func biometric(reason: String) async throws -> Bool {
    let context = LAContext()
    var error: NSError?
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
      throw Failure(code: .unavailable, message: error?.localizedDescription ?? "No passcode or biometrics set up")
    }
    do { return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) }
    catch { return false }
  }

  private func schedule(appID: String, id: String, title: String, body: String?, at: Date, path: String?) async throws {
    let center = UNUserNotificationCenter.current()
    guard (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true else {
      throw Failure(code: .denied, message: "Notifications are off for Shell")
    }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body ?? ""
    content.sound = .default
    content.userInfo = ["appID": appID, "path": path ?? "/"]
    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, at.timeIntervalSinceNow), repeats: false)
    try await center.add(UNNotificationRequest(identifier: "\(appID):\(id)", content: content, trigger: trigger))
  }

  private static func encode(_ failure: Failure) -> String {
    let json = try? JSONSerialization.data(withJSONObject: ["code": failure.code.rawValue, "message": failure.message])
    return json.flatMap { String(data: $0, encoding: .utf8) } ?? failure.message
  }
}
