import Observation
import SwiftUI
import UIKit
import WebKit

/// One running mini app: its web view, bridge and chrome state. Retained until explicitly closed or Shell exits.
@Observable final class MiniAppSession: NSObject, Identifiable {
  let app: InstalledApp
  let webView: WKWebView
  /// What the chrome shows: the camera preview (when running) beneath the web view.
  let container: MiniAppContainer
  @ObservationIgnored lazy var camera: CameraController = {
    let camera = CameraController(appID: app.id, webView: webView) { [weak self] event, payload in self?.emit(event, payload) }
    camera.setVisible(isForeground)
    container.insertBackground(camera.preview)
    return camera
  }()
  var title: String
  var toast: Toast?
  /// True until the first page load ends; the chrome shows a splash with the app icon meanwhile.
  var launching = true
  private(set) var isForeground = false

  /// Explicit close requested through the SDK.
  @ObservationIgnored var onClose: () -> Void = {}
  @ObservationIgnored private var toastTask: Task<Void, Never>?

  var id: String { app.id }

  struct Toast: Equatable {
    var message: String
    var kind: String?
  }

  init(app: InstalledApp, bundleDir: URL, path: String) {
    self.app = app
    title = app.manifest.name

    let config = WKWebViewConfiguration()
    config.websiteDataStore = WKWebsiteDataStore(forIdentifier: app.dataStoreID)
    config.setURLSchemeHandler(
      SchemeHandler(bundleDir: bundleDir, entry: app.manifest.entryPath, filesDir: CameraController.filesDir(for: app.id)),
      forURLScheme: SchemeHandler.scheme
    )
    config.allowsInlineMediaPlayback = true
    config.userContentController.addUserScript(WKUserScript(
      source: """
      document.documentElement.appendChild(Object.assign(document.createElement("link"), { rel: "stylesheet", href: "/_shell/base.css" }))
      """,
      injectionTime: .atDocumentStart,
      forMainFrameOnly: true
    ))
    // Apps should feel native: no pinch zoom and no zoom-in when focusing inputs under 16px.
    config.userContentController.addUserScript(WKUserScript(
      source: """
      document.querySelectorAll('meta[name="viewport"]').forEach((m) => m.remove())
      document.head.appendChild(Object.assign(document.createElement("meta"), {
        name: "viewport",
        content: "width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover",
      }))
      """,
      injectionTime: .atDocumentEnd,
      forMainFrameOnly: true
    ))
    webView = WKWebView(frame: .zero, configuration: config)
    webView.isInspectable = true
    webView.allowsBackForwardNavigationGestures = true
    webView.scrollView.keyboardDismissMode = .interactive
    webView.hideKeyboardAccessoryBar()
    // The container resizes the web view for the keyboard; WebKit must not add its own insets.
    webView.scrollView.contentInsetAdjustmentBehavior = .never
    container = MiniAppContainer(webView: webView)
    super.init()

    config.userContentController.addScriptMessageHandler(NativeBridge(session: self), contentWorld: .page, name: "shell")
    webView.navigationDelegate = self
    webView.uiDelegate = self
    // WebKit's back swipe covers in-app history; at the first page, the same edge swipe returns home.
    let edgeSwipe = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(swipedFromEdge))
    edgeSwipe.edges = .left
    edgeSwipe.delegate = self
    webView.addGestureRecognizer(edgeSwipe)
    load(path: path)
  }

  @objc private func swipedFromEdge(_ gesture: UIScreenEdgePanGestureRecognizer) {
    guard gesture.state == .ended, AppModel.shared.active === self else { return }
    if gesture.translation(in: webView).x > 80 || gesture.velocity(in: webView).x > 500 { AppModel.shared.dismiss() }
  }

  func load(path: String) {
    webView.load(URLRequest(url: Self.url(appID: app.id, path: path)))
  }

  /// Breaks the bridge's retain cycle. Call when the session goes away.
  func tearDown() {
    webView.configuration.userContentController.removeAllScriptMessageHandlers()
    toastTask?.cancel()
    webView.stopLoading()
    camera.tearDown()
    SpeechController.shared.stopIfOwned(by: self)
  }

  /// Visibility follows both the selected app and Shell's iOS scene state.
  func setForeground(_ foreground: Bool) {
    guard isForeground != foreground else { return }
    isForeground = foreground
    if !foreground { container.endEditing(true) }
    emit("visibility", foreground ? "foreground" : "background")
  }

  /// Delivers an event to `shell.on(event, …)` listeners.
  func emit(_ event: String, _ payload: some Encodable) {
    guard let json = try? JSONEncoder().encode(payload), let body = String(data: json, encoding: .utf8) else { return }
    webView.evaluateJavaScript("window.__shell?.emit(\"\(event)\", \(body))")
  }

  func showToast(_ toast: Toast) {
    self.toast = toast
    toastTask?.cancel()
    toastTask = Task {
      try? await Task.sleep(for: .seconds(2.5))
      guard !Task.isCancelled else { return }
      self.toast = nil
    }
  }

  /// The chrome forces dark; this keeps the web view and anything it presents on the system appearance.
  func setAppearance(_ scheme: ColorScheme) {
    webView.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
  }

  /// Top-most controller above the web view, or `nil` when it isn't on screen.
  var presenter: UIViewController? {
    var top = webView.window?.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top
  }

  /// Presents native UI (alerts, sheets, scanner) over the app in the app's appearance.
  func present(_ controller: UIViewController, completion: (() -> Void)? = nil) {
    controller.overrideUserInterfaceStyle = webView.overrideUserInterfaceStyle
    presenter?.present(controller, animated: true, completion: completion)
  }

  static func url(appID: String, path: String) -> URL {
    URL(string: "\(SchemeHandler.scheme)://\(appID)/\(path.drop { $0 == "/" })")!
  }
}

extension MiniAppSession: WKNavigationDelegate, WKUIDelegate {
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    launching = false
    emit("visibility", isForeground ? "foreground" : "background")
  }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { launching = false }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { launching = false }

  /// Keeps the app on its own origin; anything else opens outside Shell.
  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
    guard let url = action.request.url else { return .cancel }
    let ownOrigin = url.scheme == SchemeHandler.scheme && url.host() == app.id
    if ownOrigin || url.scheme == "about" || action.targetFrame?.isMainFrame == false { return .allow }
    await UIApplication.shared.open(url)
    return .cancel
  }

  /// `target="_blank"` and `window.open` go to Safari.
  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if let url = action.request.url { UIApplication.shared.open(url) }
    return nil
  }
}

extension WKWebView {
  /// Removes the ‹ › ✓ bar WebKit shows above the keyboard. WebKit has no API for it, so this swaps
  /// the private content view's class for a subclass whose `inputAccessoryView` is nil (the same
  /// approach react-native-webview uses). Swipe down on the page to dismiss the keyboard instead.
  func hideKeyboardAccessoryBar() {
    guard let content = scrollView.subviews.first(where: { NSStringFromClass(type(of: $0)).hasPrefix("WKContent") }) else { return }
    let base: AnyClass = type(of: content)
    let name = "\(NSStringFromClass(base))_ShellNoAccessory"
    let subclass: AnyClass
    if let existing = NSClassFromString(name) {
      subclass = existing
    } else {
      guard let created = objc_allocateClassPair(base, name, 0) else { return }
      let noAccessory: @convention(block) (AnyObject) -> UIView? = { _ in nil }
      class_addMethod(created, #selector(getter: UIResponder.inputAccessoryView), imp_implementationWithBlock(noAccessory), "@@:")
      objc_registerClassPair(created)
      subclass = created
    }
    object_setClass(content, subclass)
  }
}

extension MiniAppSession: UIGestureRecognizerDelegate {
  /// Only the first page swipes home; deeper pages leave the edge to WebKit's back gesture.
  func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
    gesture is UIScreenEdgePanGestureRecognizer ? !webView.canGoBack : true
  }

  func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
