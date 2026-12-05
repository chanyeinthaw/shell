import SwiftUI

/// Sheet behind the home screen's + button, in two steps:
/// 1. Enter or paste a manifest URL, then Next fetches the manifest.
/// 2. The app's details with Install / Update / Open. Progress shows here while the sheet stays
///    open; closing it leaves the download running on the app's home screen tile.
struct InstallSheet: View {
  /// Called with the app to open. The presenter opens it after the sheet is gone,
  /// since a full-screen cover can't present while the sheet is dismissing.
  let onFinish: (String) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var found: Found?

  struct Found: Hashable {
    var manifest: Manifest
    var manifestURL: URL
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        if found != nil {
          CircleButton(title: "Back", systemImage: "chevron.left") { found = nil }
        }
        Spacer()
        CircleButton(title: "Close", systemImage: "xmark") { dismiss() }
      }
      .padding(.horizontal, 20)
      .padding(.top, 20)
      .frame(height: 52, alignment: .bottom)

      Group {
        if let found {
          AppStep(manifest: found.manifest, manifestURL: found.manifestURL) { id in
            onFinish(id)
            dismiss()
          }
          .transition(.move(edge: .trailing).combined(with: .opacity))
        } else {
          URLStep { found = $0 }
            .transition(.move(edge: .leading).combined(with: .opacity))
        }
      }
      .frame(maxHeight: .infinity)
    }
    .animation(.snappy, value: found)
    .presentationDetents([.medium])
    .presentationDragIndicator(.visible)
    .presentationCornerRadius(32)
  }
}

// MARK: - Step 1: URL

private struct URLStep: View {
  let onFound: (InstallSheet.Found) -> Void

  @State private var text = ""
  @State private var loading = false
  @State private var error: String?
  @FocusState private var focused: Bool

  private var url: URL? {
    URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.scheme?.hasPrefix("http") == true ? $0 : nil }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Add App").font(.title2.bold())

      HStack(spacing: 10) {
        Image(systemName: "link").foregroundStyle(.secondary)
        TextField("Manifest URL", text: $text)
          .keyboardType(.URL)
          .textContentType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .submitLabel(.next)
          .focused($focused)
          .onSubmit { Task { await next() } }
        if text.isEmpty {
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

      if let error {
        Label(error, systemImage: "exclamationmark.circle.fill")
          .font(.footnote)
          .foregroundStyle(.red)
      }

      Spacer(minLength: 0)

      PrimaryButton(title: "Next", busy: loading, enabled: url != nil) { Task { await next() } }
    }
    .padding(.horizontal, 24)
    .padding(.bottom, 24)
    .animation(.snappy, value: error)
    .onChange(of: text) { error = nil }
    .onAppear { focused = true }
  }

  private func next() async {
    guard let url, !loading else { return }
    loading = true
    defer { loading = false }
    do {
      onFound(.init(manifest: try await Registry.fetchManifest(url), manifestURL: url))
    } catch {
      self.error = error.localizedDescription
    }
  }
}

// MARK: - Step 2: app details

private struct AppStep: View {
  let manifest: Manifest
  let manifestURL: URL
  let onOpen: (String) -> Void

  @Environment(AppModel.self) private var model

  private var registry: Registry { model.registry }
  private var phase: Registry.Phase? { registry.activities[manifest.id]?.phase }
  private var failure: String? { registry.failures[manifest.id]?.reason }
  private var installed: InstalledApp? { registry.app(manifest.id) }
  private var isNewer: Bool {
    guard let installed else { return true }
    return manifest.version.compare(installed.manifest.version, options: .numeric) == .orderedDescending
  }

  private var iconURL: URL? {
    manifest.icon.flatMap { URL(string: $0, relativeTo: manifestURL)?.absoluteURL }
  }

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)

      ZStack {
        AsyncImage(url: iconURL) { $0.resizable().scaledToFill() } placeholder: { Color(.tertiarySystemFill) }
          .appIconShape(size: 96, border: manifest.iconBorder ?? false)
        if let phase {
          Squircle().fill(.black.opacity(0.45)).frame(width: 96, height: 96)
          ProgressPie(phase: phase, size: 36)
        }
      }
      .animation(.snappy, value: phase)

      Text(manifest.name).font(.title2.bold()).padding(.top, 16)
      Text(details)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.top, 4)

      if let failure {
        Label(failure, systemImage: "exclamationmark.circle.fill")
          .font(.footnote)
          .foregroundStyle(.red)
          .multilineTextAlignment(.center)
          .padding(.top, 12)
      }

      Spacer(minLength: 0)

      action
    }
    .padding(.horizontal, 24)
    .padding(.bottom, 24)
    .animation(.snappy, value: failure)
  }

  /// "1.2.0 · example.com", or the version change for an update.
  private var details: String {
    let host = manifestURL.host() ?? manifest.id
    guard let installed, isNewer else { return "\(manifest.version) · \(host)" }
    return "\(installed.manifest.version) → \(manifest.version) · \(host)"
  }

  @ViewBuilder private var action: some View {
    if let phase {
      PrimaryButton(title: progressTitle(phase), busy: false, enabled: false) {}
    } else if installed != nil, !isNewer {
      PrimaryButton(title: "Open", busy: false, enabled: true) { onOpen(manifest.id) }
    } else {
      PrimaryButton(title: failure == nil ? (installed == nil ? "Install" : "Update") : "Try Again", busy: false, enabled: true) {
        let registry = registry
        let manifest = manifest
        let manifestURL = manifestURL
        // Outlives the sheet: closing it leaves the download on the home screen tile.
        Task { _ = try? await registry.install(manifest, from: manifestURL) }
      }
    }
  }

  private func progressTitle(_ phase: Registry.Phase) -> String {
    switch phase {
    case .waiting: "Waiting…"
    case let .downloading(fraction?): "Downloading \(Int(fraction * 100))%"
    case .downloading(nil): "Downloading…"
    case .installing: "Installing…"
    }
  }
}

// MARK: - Shared

/// Small round icon button for the sheet's top corners.
private struct CircleButton: View {
  let title: String
  let systemImage: String
  let action: () -> Void

  var body: some View {
    Button(title, systemImage: systemImage, action: action)
      .labelStyle(.iconOnly)
      .font(.body.weight(.semibold))
      .foregroundStyle(.secondary)
      .frame(width: 32, height: 32)
      .background(Color(.tertiarySystemFill), in: .circle)
  }
}

/// Full-width capsule in the label color, like the other primary actions in Shell.
private struct PrimaryButton: View {
  let title: String
  let busy: Bool
  let enabled: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      ZStack {
        Text(title).opacity(busy ? 0 : 1)
        if busy { ProgressView().tint(Color(.systemBackground)) }
      }
      .font(.headline)
      .monospacedDigit()
      .frame(maxWidth: .infinity, minHeight: 56)
      .foregroundStyle(Color(.systemBackground))
      .background(Color.primary.opacity(enabled || busy ? 1 : 0.25), in: .capsule)
    }
    .disabled(!enabled || busy)
  }
}
