import SwiftUI

struct HomeView: View {
  @Environment(AppModel.self) private var model
  @State private var adding = false
  @State private var openAfterAdding: String?
  @State private var removing: InstalledApp?
  /// App id whose failed install or update the user tapped.
  @State private var failedID: String?

  @Environment(\.colorScheme) private var colorScheme

  private let columns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 4)

  var body: some View {
    @Bindable var model = model
    NavigationStack {
      ScrollView {
        LazyVGrid(columns: columns, spacing: 24) {
          ForEach(model.registry.apps) { app in
            let activity = model.registry.activities[app.id]
            Button { tap(app.id) } label: {
              AppTile(
                name: app.manifest.name,
                icon: .image(icon(for: app)),
                border: app.manifest.iconBorder ?? false,
                phase: activity?.phase,
                failed: model.registry.failures[app.id] != nil,
                running: app.manifest.runsInBackground == true && model.sessions[app.id] != nil
              ) {
                if model.sessions[app.id] != nil {
                  Button("Close App", systemImage: "xmark.circle") { model.close(app.id) }
                }
                if activity != nil {
                  Button("Cancel Update", systemImage: "xmark.circle") { model.registry.cancel(app.id) }
                } else {
                  if app.manifestURL != nil {
                    Button("Check for Update", systemImage: "arrow.down.circle") { Task { await update(app) } }
                  }
                  // Confirm first: removing the tile while its own context menu is still dismissing crashes.
                  Button("Remove", systemImage: "trash", role: .destructive) { removing = app }
                }
              }
            }
            .buttonStyle(.plain)
          }
          // New installs show as tiles from the moment they start, like the Home Screen.
          ForEach(pendingIDs, id: \.self) { id in
            let activity = model.registry.activities[id]
            let failure = model.registry.failures[id]
            Button { tap(id) } label: {
              AppTile(
                name: activity?.manifest.name ?? failure?.manifest.name ?? id,
                icon: .url(activity?.iconURL ?? failure?.iconURL),
                border: (activity?.manifest ?? failure?.manifest)?.iconBorder ?? false,
                phase: activity?.phase,
                failed: failure != nil
              ) {
                if activity != nil {
                  Button("Cancel Download", systemImage: "xmark.circle") { model.registry.cancel(id) }
                } else {
                  Button("Retry", systemImage: "arrow.clockwise") { Task { try? await model.registry.retry(id) } }
                  Button("Remove", systemImage: "trash", role: .destructive) { model.registry.dismissFailure(id) }
                }
              }
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
      }
      .overlay {
        if model.registry.apps.isEmpty && pendingIDs.isEmpty {
          ContentUnavailableView("No Apps", systemImage: "square.dashed", description: Text("Install one from a manifest URL."))
        }
      }
      .refreshable {
        await model.restoreLibrary()
        await updateAll()
      }
      .navigationTitle("Apps")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .principal) { Color.clear }
        ToolbarItem(placement: .topBarLeading) { BrandTitle() }
          .hidingSharedBackground()
        ToolbarItem(placement: .topBarTrailing) {
          if model.identity.user != nil {
            Menu("Account", systemImage: "person.crop.circle") {
              Button("Sync Apps", systemImage: "arrow.triangle.2.circlepath") { Task { await model.restoreLibrary() } }
                .disabled(model.syncingLibrary)
              Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right") { Task { await model.signOut() } }
            }
          } else {
            Button("Sign In") { Task { await model.signIn() } }
              .disabled(model.identity.signingIn)
          }
        }
        ToolbarItem(placement: .primaryAction) {
          Button("Add App", systemImage: "plus") { adding = true }
        }
      }
      .sheet(isPresented: $adding) {
        if let id = openAfterAdding { model.open(id) }
        openAfterAdding = nil
      } content: {
        InstallSheet { openAfterAdding = $0 }
      }
      .alert(
        failedTitle,
        isPresented: Binding { failedID != nil } set: { if !$0 { failedID = nil } },
        presenting: failedID
      ) { id in
        Button("Retry") { Task { try? await model.registry.retry(id) } }
        Button("Cancel", role: .cancel) { model.registry.dismissFailure(id) }
      } message: { id in
        Text(model.registry.failures[id]?.reason ?? "")
      }
      .confirmationDialog(
        "Remove \(removing?.manifest.name ?? "app")?",
        isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } },
        titleVisibility: .visible,
        presenting: removing
      ) { app in
        Button("Remove", role: .destructive) { Task { await model.remove(app) } }
      } message: { _ in
        Text("Its data is deleted too.")
      }
      .alert(model.notice ?? "", isPresented: Binding { model.notice != nil } set: { if !$0 { model.notice = nil } }) {
        Button("OK") {}
      }
      .alert("Error", isPresented: Binding { model.error != nil } set: { if !$0 { model.error = nil } }) {
        Button("OK") {}
      } message: {
        Text(model.error ?? "")
      }
    }
    .fullScreenCover(item: $model.active) { MiniAppView(session: $0, scheme: colorScheme) }
  }

  /// Apps being installed for the first time, or whose first install failed.
  private var pendingIDs: [String] {
    let installed = Set(model.registry.apps.map(\.id))
    return Set(model.registry.activities.keys).union(model.registry.failures.keys).subtracting(installed).sorted()
  }

  private var failedTitle: String {
    let name = failedID.flatMap { model.registry.failures[$0]?.manifest.name } ?? "App"
    return model.registry.app(failedID ?? "") == nil ? "Couldn't Install \(name)" : "Couldn't Update \(name)"
  }

  /// Opens the app, or explains a failed install. Does nothing while it downloads.
  private func tap(_ id: String) {
    if model.registry.failures[id] != nil { return failedID = id }
    model.open(id)
  }

  private func icon(for app: InstalledApp) -> UIImage? {
    app.manifest.icon.flatMap { UIImage(contentsOfFile: model.registry.bundleDir(for: app.id).appending(path: $0).path) }
  }

  private func update(_ app: InstalledApp) async {
    guard model.registry.activities[app.id] == nil else { return }
    do {
      if try await model.registry.update(app) {
        model.notice = "\(app.manifest.name) updated to \(model.registry.app(app.id)?.manifest.version ?? "the latest version")"
      } else {
        model.notice = "\(app.manifest.name) is up to date"
      }
    } catch is CancellationError {
    } catch where model.registry.failures[app.id] != nil {
      // Shown on the tile.
    } catch {
      model.error = error.localizedDescription
    }
  }

  /// Checks every app, then lets the downloads continue on their tiles after the refresh ends.
  private func updateAll() async {
    for app in model.registry.apps where model.registry.activities[app.id] == nil {
      guard let manifestURL = app.manifestURL else { continue }
      do {
        let remote = try await Registry.fetchManifest(manifestURL)
        guard remote.version.compare(app.manifest.version, options: .numeric) == .orderedDescending else { continue }
        Task { _ = try? await model.registry.install(remote, from: manifestURL) }
      } catch {
        model.error = "\(app.manifest.name): \(error.localizedDescription)"
      }
    }
  }
}

/// Shell glyph + "Apps", leading in the bar.
private struct BrandTitle: View {
  var body: some View {
    HStack(spacing: 8) {
      Image("Shell")
        .resizable()
        .scaledToFit()
        .frame(height: 22)
        .accessibilityHidden(true)
      Text("Apps").font(.title2.bold())
    }
    .fixedSize()
  }
}

private extension ToolbarContent {
  /// iOS 26 puts toolbar items on a glass capsule; the title shouldn't have one.
  @ToolbarContentBuilder func hidingSharedBackground() -> some ToolbarContent {
    if #available(iOS 26, *) {
      sharedBackgroundVisibility(.hidden)
    } else {
      self
    }
  }
}

struct AppIcon: View {
  let image: UIImage?
  var size: CGFloat = 44
  /// The app's `iconBorder` manifest flag.
  var border = false

  var body: some View {
    Group {
      if let image { Image(uiImage: image).resizable().scaledToFill() } else { Color.secondary.opacity(0.2) }
    }
    .appIconShape(size: size, border: border)
  }
}

/// Where a tile's icon comes from: the installed bundle, or the release folder while installing.
enum TileIcon {
  case image(UIImage?)
  case url(URL?)
}

/// Icon + name, with the Home Screen's install states: a dimmed icon with a progress pie while
/// waiting, downloading or installing, and a badge when an install or update failed.
/// The context menu hangs off the icon alone so the long-press preview is just the icon.
private struct AppTile<Menu: View>: View {
  let name: String
  let icon: TileIcon
  let border: Bool
  let phase: Registry.Phase?
  let failed: Bool
  var running = false
  @ViewBuilder let menu: Menu

  private var label: String {
    switch phase {
    case .waiting: "Waiting…"
    case .downloading: "Loading…"
    case .installing: "Installing…"
    case nil: name
    }
  }

  var body: some View {
    VStack(spacing: 8) {
      iconView
        .overlay {
          if let phase {
            ZStack {
              Squircle().fill(.black.opacity(0.45))
              ProgressPie(phase: phase)
            }
          }
        }
        .overlay(alignment: .topTrailing) {
          if failed {
            Image(systemName: "exclamationmark.circle.fill")
              .font(.title3)
              .symbolRenderingMode(.palette)
              .foregroundStyle(.white, .red)
              .offset(x: 6, y: -6)
          }
        }
        .contentShape(.contextMenuPreview, Squircle())
        .contextMenu { menu }
      HStack(spacing: 4) {
        if running {
          Circle()
            .fill(.blue)
            .frame(width: 6, height: 6)
            .accessibilityHidden(true)
        }
        Text(label)
          .font(.footnote)
          .foregroundStyle(phase == nil ? .primary : .secondary)
          .lineLimit(1)
      }
    }
    .frame(maxWidth: .infinity)
    .contentShape(.rect)
    .accessibilityElement(children: .combine)
    .accessibilityValue(running ? "Running" : "")
  }

  @ViewBuilder private var iconView: some View {
    switch icon {
    case let .image(image):
      AppIcon(image: image, size: 64, border: border)
    case let .url(url):
      AsyncImage(url: url) { image in
        image.resizable().scaledToFill()
      } placeholder: {
        Color.secondary.opacity(0.2)
      }
      .appIconShape(size: 64, border: border)
    }
  }
}

/// The Home Screen's download indicator: a ring with a pie that fills with progress. It only
/// animates when progress changes; waiting is a static empty ring and installing a full pie.
private struct ProgressPie: View {
  let phase: Registry.Phase

  private var fraction: Double {
    switch phase {
    case .waiting: 0
    case let .downloading(fraction): fraction ?? 0
    case .installing: 1
    }
  }

  var body: some View {
    ZStack {
      Circle().stroke(.white.opacity(0.9), lineWidth: 2)
      PieSlice(fraction: fraction).fill(.white.opacity(0.9)).padding(4)
    }
    .frame(width: 26, height: 26)
    .animation(.linear(duration: 0.2), value: fraction)
    .accessibilityLabel(phase == .waiting ? "Waiting" : "\(Int(fraction * 100)) percent")
  }
}

private nonisolated struct PieSlice: Shape {
  var fraction: Double

  var animatableData: Double {
    get { fraction }
    set { fraction = newValue }
  }

  func path(in rect: CGRect) -> Path {
    var path = Path()
    guard fraction > 0 else { return path }
    let center = CGPoint(x: rect.midX, y: rect.midY)
    path.move(to: center)
    path.addArc(center: center, radius: min(rect.width, rect.height) / 2,
                startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * min(fraction, 1)), clockwise: false)
    path.closeSubpath()
    return path
  }
}
