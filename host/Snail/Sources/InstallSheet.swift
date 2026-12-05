import SwiftUI

/// Sheet behind the home screen's + button. Typing or pasting a manifest URL previews the app
/// (icon, name, version, install state); Install then downloads that exact manifest and opens the app.
struct InstallSheet: View {
  /// Called with the app to open. The presenter opens it after the sheet is gone,
  /// since a full-screen cover can't present while the sheet is dismissing.
  let onFinish: (String) -> Void

  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State private var text = ""
  @State private var preview = Preview.idle
  @State private var installing = false
  @State private var installError: String?
  @FocusState private var focused: Bool

  enum Preview: Equatable {
    case idle
    case loading
    case loaded(Manifest, URL)
    case failed(String)
  }

  private var url: URL? {
    URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.scheme?.hasPrefix("http") == true ? $0 : nil }
  }

  private var error: String? {
    if let installError { return installError }
    if case let .failed(message) = preview { return message }
    return nil
  }

  var body: some View {
    VStack(spacing: 20) {
      HStack {
        Text("Add App").font(.title2.bold())
        Spacer()
        Button("Close", systemImage: "xmark") { dismiss() }
          .labelStyle(.iconOnly)
          .font(.body.weight(.semibold))
          .foregroundStyle(.secondary)
          .frame(width: 32, height: 32)
          .background(Color(.tertiarySystemFill), in: .circle)
      }

      field

      if case let .loaded(manifest, manifestURL) = preview {
        PreviewCard(manifest: manifest, manifestURL: manifestURL, installed: model.registry.app(manifest.id))
          .transition(.opacity.combined(with: .scale(scale: 0.97)))
      }

      if let error {
        Label(error, systemImage: "exclamationmark.circle.fill")
          .font(.footnote)
          .foregroundStyle(.red)
          .frame(maxWidth: .infinity, alignment: .leading)
          .transition(.opacity)
      }

      Spacer(minLength: 0)

      actionButton
    }
    .padding(24)
    .animation(.snappy, value: preview)
    .animation(.snappy, value: installError)
    .presentationDetents([.height(isLoaded ? 380 : 280)])
    .presentationDragIndicator(.visible)
    .presentationCornerRadius(32)
    .interactiveDismissDisabled(installing)
    .onAppear { focused = true }
    .task(id: url) { await load() }
  }

  private var isLoaded: Bool {
    if case .loaded = preview { true } else { false }
  }

  private var field: some View {
    HStack(spacing: 10) {
      Image(systemName: "link").foregroundStyle(.secondary)
      TextField("Manifest URL", text: $text)
        .keyboardType(.URL)
        .textContentType(.URL)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .submitLabel(.go)
        .focused($focused)
        .onSubmit { Task { await install() } }
      if preview == .loading {
        ProgressView()
      } else if text.isEmpty {
        PasteButton(payloadType: String.self) { text = $0.first ?? "" }
          .labelStyle(.iconOnly)
          .buttonBorderShape(.capsule)
      } else {
        Button("Clear", systemImage: "xmark.circle.fill") { text = "" }
          .labelStyle(.iconOnly)
          .foregroundStyle(.tertiary)
      }
    }
    .padding(.horizontal, 16)
    .frame(height: 56)
    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 16, style: .continuous))
  }

  private var actionButton: some View {
    let label: String
    var enabled = true
    switch preview {
    case let .loaded(manifest, _):
      label = switch model.registry.app(manifest.id) {
      case nil: "Install"
      case let app? where manifest.version.compare(app.manifest.version, options: .numeric) == .orderedDescending: "Update"
      case _?: "Open"
      }
    default:
      label = "Install"
      enabled = false
    }

    return Button { Task { await install() } } label: {
      ZStack {
        Text(label).opacity(installing ? 0 : 1)
        if installing { ProgressView().tint(Color(.systemBackground)) }
      }
      .font(.headline)
      .frame(maxWidth: .infinity, minHeight: 56)
      .foregroundStyle(Color(.systemBackground))
      .background(Color.primary.opacity(enabled ? 1 : 0.25), in: .capsule)
    }
    .disabled(!enabled || installing)
  }

  /// Debounced manifest fetch; `.task(id:)` cancels it when the URL changes.
  private func load() async {
    installError = nil
    guard let url else { return preview = .idle }
    preview = .loading
    do {
      try await Task.sleep(for: .milliseconds(350))
      preview = .loaded(try await Registry.fetchManifest(url), url)
    } catch is CancellationError {
    } catch {
      preview = .failed(error.localizedDescription)
    }
  }

  private func install() async {
    guard case let .loaded(manifest, manifestURL) = preview, !installing else { return }
    if let app = model.registry.app(manifest.id), manifest.version.compare(app.manifest.version, options: .numeric) != .orderedDescending {
      onFinish(app.id)
      return dismiss()
    }
    installing = true
    installError = nil
    defer { installing = false }
    do {
      let app = try await model.registry.install(manifest, from: manifestURL)
      onFinish(app.id)
      dismiss()
    } catch {
      installError = error.localizedDescription
    }
  }
}

private struct PreviewCard: View {
  let manifest: Manifest
  let manifestURL: URL
  let installed: InstalledApp?

  /// Release folders ship the icon next to manifest.json, so the path resolves against the manifest URL.
  private var iconURL: URL? {
    manifest.icon.flatMap { URL(string: $0, relativeTo: manifestURL)?.absoluteURL }
  }

  private var status: String? {
    guard let installed else { return nil }
    return switch manifest.version.compare(installed.manifest.version, options: .numeric) {
    case .orderedDescending: "\(installed.manifest.version) → \(manifest.version)"
    case .orderedSame: "Installed"
    case .orderedAscending: "Installed \(installed.manifest.version)"
    }
  }

  var body: some View {
    HStack(spacing: 14) {
      AsyncImage(url: iconURL) { image in
        image.resizable().scaledToFill()
      } placeholder: {
        Color(.tertiarySystemFill)
      }
      .frame(width: 56, height: 56)
      .clipShape(.rect(cornerRadius: 56 * 0.225, style: .continuous))

      VStack(alignment: .leading, spacing: 3) {
        Text(manifest.name).font(.headline)
        Text("\(manifest.version) · \(manifestURL.host() ?? manifest.id)")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 0)

      if let status {
        Text(status)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 10)
          .padding(.vertical, 5)
          .background(Color(.tertiarySystemFill), in: .capsule)
      }
    }
    .padding(14)
    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 20, style: .continuous))
  }
}
