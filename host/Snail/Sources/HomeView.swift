import SwiftUI

struct HomeView: View {
  @Environment(AppModel.self) private var model
  @State private var adding = false
  @State private var openAfterAdding: String?

  @Environment(\.colorScheme) private var colorScheme

  private let columns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 4)

  var body: some View {
    @Bindable var model = model
    NavigationStack {
      ScrollView {
        LazyVGrid(columns: columns, spacing: 24) {
          ForEach(model.registry.apps) { app in
            Button { model.open(app.id) } label: {
              AppTile(app: app, icon: icon(for: app)) {
                if app.manifestURL != nil {
                  Button("Check for Update", systemImage: "arrow.down.circle") { Task { await update(app) } }
                }
                Button("Remove", systemImage: "trash", role: .destructive) { Task { await model.registry.uninstall(app) } }
              }
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
      }
      .overlay {
        if model.registry.apps.isEmpty {
          ContentUnavailableView("No Apps", systemImage: "square.dashed", description: Text("Install one from a manifest URL."))
        }
      }
      .refreshable { await updateAll() }
      .navigationTitle("Apps")
      .toolbar {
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
      .alert("Error", isPresented: Binding { model.error != nil } set: { if !$0 { model.error = nil } }) {
        Button("OK") {}
      } message: {
        Text(model.error ?? "")
      }
    }
    .fullScreenCover(item: $model.active) { MiniAppView(session: $0, scheme: colorScheme) }
  }

  private func icon(for app: InstalledApp) -> UIImage? {
    app.manifest.icon.flatMap { UIImage(contentsOfFile: model.registry.bundleDir(for: app.id).appending(path: $0).path) }
  }

  private func update(_ app: InstalledApp) async {
    do {
      if try await !model.registry.update(app) { model.error = "\(app.manifest.name) is up to date" }
    } catch {
      model.error = error.localizedDescription
    }
  }

  private func updateAll() async {
    for app in model.registry.apps where app.manifestURL != nil {
      do { _ = try await model.registry.update(app) }
      catch { model.error = "\(app.manifest.name): \(error.localizedDescription)" }
    }
  }
}

struct AppIcon: View {
  let image: UIImage?
  var size: CGFloat = 44

  var body: some View {
    Group {
      if let image { Image(uiImage: image).resizable().scaledToFill() } else { Color.secondary.opacity(0.2) }
    }
    .frame(width: size, height: size)
    .clipShape(.rect(cornerRadius: size * 0.225, style: .continuous))
  }
}

/// Icon + name. The context menu hangs off the icon alone so the long-press preview is just the
/// icon in its own shape, like the Home Screen, rather than the whole tile on a platter.
private struct AppTile<Menu: View>: View {
  let app: InstalledApp
  let icon: UIImage?
  @ViewBuilder let menu: Menu

  var body: some View {
    VStack(spacing: 8) {
      AppIcon(image: icon, size: 64)
        .contentShape(.contextMenuPreview, .rect(cornerRadius: 64 * 0.225, style: .continuous))
        .contextMenu { menu }
      Text(app.manifest.name)
        .font(.footnote)
        .lineLimit(1)
    }
    .frame(maxWidth: .infinity)
    .contentShape(.rect)
  }
}
