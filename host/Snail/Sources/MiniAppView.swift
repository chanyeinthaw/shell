import SwiftUI
import WebKit

/// Host-owned chrome around a mini app: a black bar with close, the app's icon + name and reload,
/// above a rounded card the app draws into.
///
/// The cover is forced dark so the status bar reads white on the bar. `scheme` is the real system
/// appearance, applied to the card and the web view so apps still follow light/dark.
struct MiniAppView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.scenePhase) private var scenePhase
  let session: MiniAppSession
  let scheme: ColorScheme

  var body: some View {
    VStack(spacing: 0) {
      header
      WebView(view: session.container)
        .overlay {
          if session.launching {
            ZStack {
              Color(.systemBackground)
              AppIcon(image: icon, size: 96, border: session.app.manifest.iconBorder ?? false)
            }
            .transition(.opacity)
          }
        }
        .animation(.easeOut(duration: 0.25), value: session.launching)
        .background(Color(.systemBackground))
        .clipShape(.rect(topLeadingRadius: 20, topTrailingRadius: 20))
        .environment(\.colorScheme, scheme)
        .ignoresSafeArea(edges: .bottom)
    }
    .background(.black)
    .overlay(alignment: .bottom) {
      if let toast = session.toast {
        ToastView(toast: toast).environment(\.colorScheme, scheme)
      }
    }
    .animation(.snappy, value: session.toast)
    .preferredColorScheme(.dark)
    .onAppear { session.setAppearance(scheme) }
    .onChange(of: scheme) {
      session.setAppearance(scheme)
      session.emit("appearance", scheme == .dark ? "dark" : "light")
    }
    // The camera isn't stopped on background: iOS interrupts the capture session (the camera turns
    // off) and resumes it on return, which is much faster than rebuilding it.
    .onChange(of: scenePhase) {
      guard scenePhase != .inactive else { return }
      session.emit("visibility", scenePhase == .active ? "foreground" : "background")
    }
  }

  private var header: some View {
    HStack {
      Button("Close", systemImage: "xmark") { model.close() }
        .frame(width: 44, height: 44)
      Spacer()
      HStack(spacing: 8) {
        AppIcon(image: icon, size: 28, border: session.app.manifest.iconBorder ?? false)
        Text(session.title).font(.body.weight(.medium)).lineLimit(1)
      }
      Spacer()
      Button("Reload", systemImage: "arrow.clockwise") { session.webView.reload() }
        .frame(width: 44, height: 44)
    }
    .labelStyle(.iconOnly)
    .font(.title3)
    .tint(.white)
    .foregroundStyle(.white)
    .padding(.horizontal, 4)
    .padding(.vertical, 6)
  }

  private var icon: UIImage? {
    session.app.manifest.icon.flatMap { UIImage(contentsOfFile: model.registry.bundleDir(for: session.app.id).appending(path: $0).path) }
  }
}

private struct ToastView: View {
  let toast: MiniAppSession.Toast

  private var symbol: String {
    switch toast.kind {
    case "error": "xmark.circle.fill"
    case "success": "checkmark.circle.fill"
    default: "info.circle.fill"
    }
  }

  var body: some View {
    Label(toast.message, systemImage: symbol)
    .font(.subheadline.weight(.medium))
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .background(.regularMaterial, in: .capsule)
    .padding(.bottom, 24)
    .transition(.move(edge: .bottom).combined(with: .opacity))
  }
}

private struct WebView: UIViewRepresentable {
  let view: UIView
  func makeUIView(context: Context) -> UIView { view }
  func updateUIView(_ view: UIView, context: Context) {}
}
