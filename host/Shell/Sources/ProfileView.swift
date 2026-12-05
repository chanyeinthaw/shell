import SwiftUI

/// Round account badge used in the home bar and at the top of the profile page.
struct Avatar: View {
  var size: CGFloat = 36

  var body: some View {
    Image(systemName: "person.fill")
      .font(.system(size: size * 0.42))
      .foregroundStyle(.blue)
      .frame(width: size, height: size)
      .background(Color.blue.opacity(0.16), in: .circle)
      .accessibilityLabel("Profile")
  }
}

/// Account page pushed from the home bar's avatar: account, apps, storage, about, sign out.
struct ProfileView: View {
  static let sourceURL = "https://github.com/chanyeinthaw/shell/releases/latest/download/source.json"

  @Environment(AppModel.self) private var model
  @State private var confirmingSignOut = false
  @State private var copied: String?
  @State private var updates: [(InstalledApp, Manifest)]?
  @State private var checking = false

  private var syncDetail: String {
    if model.dataSyncing { return "Syncing…" }
    if model.dataSyncError != nil { return "Retry" }
    guard let last = model.lastDataSync else { return "Not synced" }
    if Date.now.timeIntervalSince(last) < 60 { return "Just now" }
    return last.formatted(.relative(presentation: .named))
  }

  private var version: String {
    let info = Bundle.main.infoDictionary
    return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
  }

  var body: some View {
    ScrollView {
      VStack(spacing: 0) {
        header

        Group {
          ProfileRow(title: "Installed Apps", systemImage: "square.grid.2x2", detail: "\(model.registry.apps.count)") {
            InstalledAppsView()
          }
          ProfileButtonRow(title: "Check for Updates", systemImage: "arrow.down.circle", detail: updatesDetail) {
            Task { await updateAll() }
          }
        }
        .profileSection(first: true)

        Group {
          ProfileButtonRow(title: "Sync", systemImage: "arrow.triangle.2.circlepath", detail: syncDetail) {
            Task { await model.syncAll() }
          }
          .disabled(model.dataSyncing)
          if let error = model.dataSyncError, !model.dataSyncing {
            Text(error)
              .font(.footnote)
              .foregroundStyle(.red)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal, 20)
              .padding(.bottom, 8)
          }
          ProfileRow(title: "Storage", systemImage: "internaldrive", detail: nil) { StorageView() }
        }
        .profileSection()

        Group {
          RowContent(title: "Version", systemImage: "info.circle", detail: version, chevron: false, color: .primary)
          ProfileButtonRow(title: "SideStore Source", systemImage: "link", detail: copied == "source" ? "Copied" : nil) {
            UIPasteboard.general.string = Self.sourceURL
            flash("source")
          }
        }
        .profileSection()

        ProfileButtonRow(title: "Sign Out", systemImage: "rectangle.portrait.and.arrow.right", detail: nil, role: .destructive) {
          confirmingSignOut = true
        }
        .profileSection()
      }
      .padding(.bottom, 32)
    }
    .navigationBarTitleDisplayMode(.inline)
    .task { await checkUpdates() }
    .alert("Sign out of Shell?", isPresented: $confirmingSignOut) {
      Button("Cancel", role: .cancel) {}
      Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
    } message: {
      Text("Your apps stay in your account and come back when you sign in again.")
    }
  }

  private var header: some View {
    VStack(spacing: 0) {
      Avatar(size: 112).padding(.top, 16)
      Text("Shell Account").font(.title.bold()).padding(.top, 16)
      if let id = model.identity.user?.id {
        Button {
          UIPasteboard.general.string = id
          flash("id")
        } label: {
          Label(copied == "id" ? "Copied" : "\(id.prefix(4))…\(id.suffix(4))", systemImage: "doc.on.doc")
            .font(.subheadline.monospaced())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemFill), in: .capsule)
        }
        .buttonStyle(.plain)
        .padding(.top, 12)
        .accessibilityLabel("Copy account ID")
      }
    }
    .padding(.bottom, 32)
  }

  private var updatesDetail: String? {
    if checking { return "Checking…" }
    guard let updates else { return nil }
    return updates.isEmpty ? "Up to Date" : "\(updates.count) Available"
  }

  private func flash(_ key: String) {
    copied = key
    Task {
      try? await Task.sleep(for: .seconds(1.5))
      if copied == key { copied = nil }
    }
  }

  /// Compares every app's manifest URL against the installed version.
  private func checkUpdates() async {
    checking = true
    defer { checking = false }
    var found: [(InstalledApp, Manifest)] = []
    for app in model.registry.apps {
      guard let url = app.manifestURL, let remote = try? await Registry.fetchManifest(url),
            remote.version.compare(app.manifest.version, options: .numeric) == .orderedDescending else { continue }
      found.append((app, remote))
    }
    updates = found
  }

  /// Starts every available update (progress shows on the home screen tiles), or checks again
  /// when none were found.
  private func updateAll() async {
    guard !checking else { return }
    guard let updates, !updates.isEmpty else { return await checkUpdates() }
    let registry = model.registry
    for (app, remote) in updates {
      guard let url = app.manifestURL else { continue }
      Task { _ = try? await registry.install(remote, from: url) }
    }
    self.updates = []
  }
}

// MARK: - Installed apps

/// Every installed app with an Open pill; long-press or swipe to remove.
private struct InstalledAppsView: View {
  @Environment(AppModel.self) private var model
  @State private var removing: InstalledApp?

  var body: some View {
    let apps = model.registry.apps
    List {
      PageHeader(title: "Installed Apps", subtitle: apps.count == 1 ? "1 app" : "\(apps.count) apps")
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets())

      ForEach(apps) { app in
        AppListRow(app: app, subtitle: [app.manifest.version, app.manifestURL?.host()].compactMap(\.self).joined(separator: " · ")) {
          Button("Open") { open(app) }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .overlay(Capsule().strokeBorder(Color(.separator)))
            .buttonStyle(.plain)
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 64 }
        .swipeActions { Button("Remove", systemImage: "trash", role: .destructive) { removing = app }.tint(.red) }
        .contextMenu { Button("Remove", systemImage: "trash", role: .destructive) { removing = app } }
      }
    }
    .listStyle(.plain)
    .overlay {
      if apps.isEmpty { ContentUnavailableView("No Apps", systemImage: "square.dashed") }
    }
    .navigationBarTitleDisplayMode(.inline)
    .alert("Remove \(removing?.manifest.name ?? "app")?", isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } }, presenting: removing) { app in
      Button("Cancel", role: .cancel) {}
      Button("Remove", role: .destructive) { Task { await model.remove(app) } }
    } message: { _ in
      Text("Its data is deleted too.")
    }
  }

  private func open(_ app: InstalledApp) {
    model.open(app.id)
  }
}

// MARK: - Storage

/// Total, an Apps/Data breakdown bar, then each app's usage. Tap an app to clear its data.
private struct StorageView: View {
  @Environment(AppModel.self) private var model
  @State private var clearing: InstalledApp?
  /// Bumped after clearing so sizes are measured again.
  @State private var revision = 0

  var body: some View {
    let registry = model.registry
    let rows = registry.apps
      .map { (app: $0, bundle: registry.bundleSize($0), data: registry.dataSize($0)) }
      .sorted { $0.bundle + $0.data > $1.bundle + $1.data }
    let bundles = rows.reduce(0) { $0 + $1.bundle }
    let data = rows.reduce(0) { $0 + $1.data }

    List {
      VStack(alignment: .leading, spacing: 16) {
        PageHeader(title: Self.format(bundles + data), subtitle: "Apps and web data")
          .padding(.horizontal, -20)
        UsageBar(parts: [Double(bundles), Double(data)])
        HStack(spacing: 20) {
          Legend(color: .primary, label: "Apps", value: Self.format(bundles))
          Legend(color: .primary.opacity(0.25), label: "Web data", value: Self.format(data))
        }
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 24)
      .listRowSeparator(.hidden)
      .listRowInsets(EdgeInsets())

      ForEach(rows, id: \.app.id) { row in
        Button { clearing = row.app } label: {
          AppListRow(app: row.app, subtitle: "App \(Self.format(row.bundle)) · Web data \(Self.format(row.data))") {
            Text(Self.format(row.bundle + row.data)).foregroundStyle(.secondary)
          }
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 64 }
      }
    }
    .listStyle(.plain)
    .id(revision)
    .navigationBarTitleDisplayMode(.inline)
    .alert("Clear this app's data?", isPresented: Binding { clearing != nil } set: { if !$0 { clearing = nil } }, presenting: clearing) { app in
      Button("Cancel", role: .cancel) {}
      Button("Clear Data", role: .destructive) {
        Task {
          await registry.clearData(app)
          revision += 1
        }
      }
    } message: { app in
      Text("Clears \(app.manifest.name) web data and secure settings. Synced documents and pending writes are kept.")
    }
  }

  private static func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

/// Large left-aligned title with a secondary line, at the top of a pushed page.
private struct PageHeader: View {
  let title: String
  let subtitle: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(.largeTitle.bold())
      Text(subtitle).foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 20)
    .padding(.top, 8)
    .padding(.bottom, 16)
  }
}

/// Icon, name and a secondary line, with trailing content.
private struct AppListRow<Trailing: View>: View {
  let app: InstalledApp
  let subtitle: String
  @ViewBuilder let trailing: () -> Trailing
  @Environment(AppModel.self) private var model

  var body: some View {
    HStack(spacing: 14) {
      AppIcon(image: model.registry.iconImage(app), size: 50, border: app.manifest.iconBorder ?? false)
      VStack(alignment: .leading, spacing: 3) {
        Text(app.manifest.name).font(.body.weight(.semibold))
        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
      }
      Spacer(minLength: 8)
      trailing()
    }
    .padding(.vertical, 12)
    .contentShape(.rect)
  }
}

/// Horizontal bar split proportionally between `parts`, darkest first.
private struct UsageBar: View {
  let parts: [Double]

  var body: some View {
    let total = max(parts.reduce(0, +), 1)
    GeometryReader { geometry in
      HStack(spacing: 2) {
        ForEach(parts.indices, id: \.self) { index in
          Rectangle()
            .fill(index == 0 ? Color.primary : Color.primary.opacity(0.25))
            .frame(width: max(geometry.size.width * parts[index] / total - 2, 0))
        }
      }
    }
    .frame(height: 12)
    .background(Color(.secondarySystemFill))
    .clipShape(.capsule)
  }
}

private struct Legend: View {
  let color: Color
  let label: String
  let value: String

  var body: some View {
    HStack(spacing: 6) {
      Circle().fill(color).frame(width: 8, height: 8)
      Text(label)
      Text(value).foregroundStyle(.secondary)
    }
    .font(.subheadline)
  }
}

// MARK: - Rows

private extension View {
  /// Groups rows like World's profile: a hairline between groups, none above the first.
  func profileSection(first: Bool = false) -> some View {
    VStack(spacing: 0) {
      if !first { Divider().padding(.horizontal, 20).padding(.vertical, 8) }
      self
    }
  }
}

/// Icon, title, optional detail and a chevron; pushes `destination`.
private struct ProfileRow<Destination: View>: View {
  let title: String
  let systemImage: String
  let detail: String?
  @ViewBuilder let destination: () -> Destination

  var body: some View {
    NavigationLink(destination: destination) {
      RowContent(title: title, systemImage: systemImage, detail: detail, chevron: true, color: .primary)
    }
    .buttonStyle(.plain)
  }
}

/// Icon, title and optional detail; runs `action`.
private struct ProfileButtonRow: View {
  let title: String
  let systemImage: String
  let detail: String?
  var role: ButtonRole?
  let action: () -> Void

  var body: some View {
    Button(role: role, action: action) {
      RowContent(title: title, systemImage: systemImage, detail: detail, chevron: false, color: role == .destructive ? .red : .primary)
    }
    .buttonStyle(.plain)
  }
}

private struct RowContent: View {
  let title: String
  let systemImage: String
  let detail: String?
  let chevron: Bool
  let color: Color

  var body: some View {
    HStack(spacing: 16) {
      Image(systemName: systemImage).font(.title3).frame(width: 28)
      Text(title)
      Spacer()
      if let detail { Text(detail).foregroundStyle(.secondary) }
      if chevron { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
    }
    .foregroundStyle(color)
    .padding(.horizontal, 20)
    .frame(height: 56)
    .contentShape(.rect)
  }
}

extension Registry {
  /// The installed app's icon from its bundle.
  func iconImage(_ app: InstalledApp) -> UIImage? {
    app.manifest.icon.flatMap { UIImage(contentsOfFile: bundleDir(for: app.id).appending(path: $0).path) }
  }
}
