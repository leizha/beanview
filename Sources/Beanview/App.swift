import SwiftUI

@main
struct BeanviewApp: App {
  @State private var model = Browser()
  var body: some Scene {
    Window("Beanview", id: "main") {
      BrowserView(model: model)
        .frame(minWidth: 720, minHeight: 420)
        .task {
          // SwiftPM launches a bare executable with activation prohibited by default.
          if NSApp.activationPolicy() == .prohibited {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
          }
          model.restore()
        }
    }
    .defaultSize(width: 1120, height: 740)
    .commands {
      CommandGroup(replacing: .newItem) {
        Button("Open Folder…") { model.choose() }.keyboardShortcut("o")
        Button("Refresh") { model.refresh() }.keyboardShortcut("r").disabled(model.root == nil)
      }
    }
  }
}

@MainActor @Observable
final class Browser {
  var root: URL?
  var tree: Folder?
  var selected: URL? {
    didSet {
      guard let selected, selected != oldValue else { return }
      query = ""
      items = []
      let library = library
      Task { await library.prioritize(selected.path) }
      update()
    }
  }
  var query = "" { didSet { update(debounce: true) } }
  var order = Order.name { didSet { update() } }
  var items = [Media]()
  var warning: String?
  var scanning = false
  private var library = Library()
  private var watcher: Watcher?
  private var scanTask: Task<Void, Never>?
  private var listTask: Task<Void, Never>?
  private var changes: Task<Void, Never>?
  private var dirty = false

  @ObservationIgnored private var viewerIndex = 0

  private func index(of url: URL) -> Int? {
    if items.indices.contains(viewerIndex), items[viewerIndex].url == url { return viewerIndex }
    guard let index = items.firstIndex(where: { $0.url == url }) else { return nil }
    viewerIndex = index
    return index
  }

  func nearbyPosters(for url: URL) -> [URL] {
    guard let index = index(of: url) else { return [] }
    return (1...5).flatMap { [index + $0, index - $0] }.compactMap { i in
      guard items.indices.contains(i), items[i].ready else { return nil }
      return Preview.frame(items[i].key, 0)
    }
  }

  func neighbor(of url: URL, offset: Int) -> Media? {
    guard let index = index(of: url),
      items.indices.contains(index + offset)
    else { return nil }
    viewerIndex = index + offset
    return items[viewerIndex]
  }

  func restore() {
    guard root == nil else { return }
    let args = CommandLine.arguments
    if let index = args.firstIndex(of: "--folder"), args.indices.contains(index + 1) {
      open(URL(filePath: args[index + 1], directoryHint: .isDirectory), remember: false)
    } else if let path = UserDefaults.standard.string(forKey: "lastFolder") {
      open(URL(filePath: path, directoryHint: .isDirectory))
    }
  }
  func choose() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.prompt = "Open"
    panel.begin { [weak self] response in
      if response == .OK, let url = panel.url { self?.open(url) }
    }
  }
  private var opening: Task<Void, Never>?
  func open(_ url: URL, remember: Bool = true) {
    opening?.cancel()
    opening = Task {
      let directory = await Task.detached(priority: .userInitiated) {
        Self.canonical(url)
      }.value
      guard !Task.isCancelled else { return }
      begin(directory, remember: remember)
    }
  }
  private nonisolated static func canonical(_ url: URL) -> URL {
    return url.withUnsafeFileSystemRepresentation { path -> URL in
      guard let path, let resolved = realpath(path, nil) else { return url }
      defer { free(resolved) }
      return URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
    }
  }
  private func begin(_ url: URL, remember: Bool) {
    scanTask?.cancel()
    changes?.cancel()
    listTask?.cancel()
    let old = library
    Task { await old.stop() }
    let store = Library()
    library = store
    tree = nil
    items = []
    warning = nil
    root = url
    selected = url
    query = ""
    scanning = false
    dirty = false
    if remember { UserDefaults.standard.set(url.path, forKey: "lastFolder") }
    watcher = Watcher(url) { [weak self] in
      Task { @MainActor in self?.refresh() }
    }
    changes = Task {
      for await _ in store.updates.stream {
        guard !Task.isCancelled else { return }
        update()
        // Show the first completed preview immediately, then coalesce bursts.
        try? await Task.sleep(for: .milliseconds(120))
      }
    }
    refresh()
  }
  func refresh() {
    guard let root else { return }
    if scanning {
      dirty = true
      return
    }
    scanning = true
    let store = library
    scanTask = Task {
      let initial = tree == nil
      let work = Task.detached(priority: .userInitiated) {
        if initial {
          var first = Scan()
          _ = try first.visit(root, recursive: false)
          try await store.reconcile(root, first, partial: true)
          await self.update()
        }
        var scan = Scan()
        let tree = try scan.visit(root)
        try await store.reconcile(root, scan)
        return (tree, scan.warning)
      }
      do {
        let (result, message) = try await withTaskCancellationHandler {
          try await work.value
        } onCancel: {
          work.cancel()
        }
        try Task.checkCancellation()
        tree = result
        warning = message
        if !result.contains(selected ?? root) { selected = root }
        update()
      } catch {
        if Task.isCancelled { return }
        warning = error.localizedDescription
      }
      scanning = false
      if dirty {
        dirty = false
        refresh()
      }
    }
  }
  private func update(debounce: Bool = false) {
    listTask?.cancel()
    guard let folder = selected ?? root else { return }
    listTask = Task {
      if debounce { try? await Task.sleep(for: .milliseconds(100)) }
      guard !Task.isCancelled else { return }
      let result = await library.listing(folder, query, order)
      if !Task.isCancelled && result != items { items = result }
    }
  }
}

struct BrowserView: View {
  @Bindable var model: Browser
  @AppStorage("squarePreviews") private var square = false
  @AppStorage("tileWidth") var width = 220.0
  @State private var playing: Media?
  @FocusState private var searchFocus: Bool

  var body: some View {
    ZStack {
      browser
        .opacity(playing == nil ? 1 : 0)
        .disabled(playing != nil)
        .accessibilityHidden(playing != nil)
      if let playing {
        MediaViewer(
          item: model.neighbor(of: playing.url, offset: 0) ?? playing,
          nearby: model.nearbyPosters(for: playing.url),
          navigate: { offset in
            if let current = self.playing,
              let next = model.neighbor(of: current.url, offset: offset)
            {
              self.playing = next
              return true
            }
            return false
          }, close: { self.playing = nil }
        )
        .ignoresSafeArea(.container, edges: .top)
      }
    }
    .toolbar(playing == nil ? .visible : .hidden, for: .windowToolbar)
    .onChange(of: model.root) { playing = nil }
  }

  private var browser: some View {
    NavigationSplitView {
      List(selection: $model.selected) {
        if let root = model.root {
          Label(root.lastPathComponent, systemImage: "folder.fill").tag(root)
          if let children = model.tree?.children {
            Section("Folders") {
              OutlineGroup(children, children: \.children) { folder in
                Label(folder.id.lastPathComponent, systemImage: "folder").tag(folder.id)
              }
            }
          }
        }
      }
      .listStyle(.sidebar)
      .navigationSplitViewColumnWidth(min: 165, ideal: 215, max: 400)
      .safeAreaInset(edge: .bottom) {
        Button {
          model.choose()
        } label: {
          Label("Open Folder…", systemImage: "folder.badge.plus")
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).padding(14)
      }
    } detail: {
      VStack(spacing: 0) {
        if let warning = model.warning {
          HStack {
            Label(warning, systemImage: "exclamationmark.triangle")
            Spacer()
            Button("Retry") { model.refresh() }
          }.padding(10)
        }
        if model.root == nil {
          ContentUnavailableView {
            Label("Beanview", systemImage: "photo.stack")
          } description: {
            Text("Open a folder to browse images and videos.")
          } actions: {
            Button("Open Folder…") { model.choose() }.buttonStyle(.borderedProminent)
          }
        } else if model.items.isEmpty {
          if model.scanning {
            ProgressView("Reading folders…").frame(maxWidth: .infinity, maxHeight: .infinity)
          } else if !model.query.isEmpty {
            ContentUnavailableView.search(text: model.query)
          } else {
            ContentUnavailableView(
              "No images or videos", systemImage: "photo.on.rectangle",
              description: Text("Select another folder or search across all subfolders."))
          }
        } else {
          PhotoGrid(items: model.items, width: width, square: square) { item in
            searchFocus = false
            playing = item
          }
          .id(model.selected)
        }
        if model.root != nil {
          Divider()
          HStack(spacing: 9) {
            Text("\(model.items.count) \(model.items.count == 1 ? "item" : "items")")
            if model.items.contains(where: { $0.key.isEmpty }) { Text("Creating previews…") }
            Spacer()
          }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).frame(height: 34)
        }
      }
      .navigationTitle(
        model.query.isEmpty ? model.selected?.lastPathComponent ?? "Beanview" : "Search Results"
      )
      .toolbar {
        if let root = model.root {
          HStack(spacing: 6) {
            Button {
              square.toggle()
            } label: {
              PreviewAspectIcon()
                .foregroundStyle(square ? Color.accentColor : Color.secondary)
                .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .accessibilityLabel("Square previews")
            .accessibilityValue(square ? "On" : "Off")
            .help(square ? "Show original proportions" : "Show square previews")
            Button {
              width = max(120, width - 20)
            } label: {
              Image(systemName: "minus").frame(width: 16, height: 22)
            }.disabled(width <= 120).help("Smaller previews")
            Slider(value: $width, in: 120...480)
              .controlSize(.small).frame(width: 92).accessibilityLabel("Tile size")
            Button {
              width = min(480, width + 20)
            } label: {
              Image(systemName: "plus").frame(width: 16, height: 22)
            }.disabled(width >= 480).help("Larger previews")
          }.buttonStyle(.plain)
          Menu {
            Picker("Sort by", selection: $model.order) {
              ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
          } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
          }.help("Sort by name or modification date")
          HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search \(root.lastPathComponent)", text: $model.query).textFieldStyle(.plain)
              .focused($searchFocus)
              .onExitCommand {
                model.query = ""
                searchFocus = false
              }
            if !model.query.isEmpty {
              Button {
                model.query = ""
              } label: {
                Image(systemName: "xmark.circle.fill")
              }.buttonStyle(.plain)
            }
          }.padding(6).frame(width: 205).background(
            .quaternary, in: RoundedRectangle(cornerRadius: 7))
        }
      }
      .background {
        Button("Find") { searchFocus = true }.keyboardShortcut("f").hidden()
      }
    }
  }
}

private struct PreviewAspectIcon: View {
  var body: some View {
    VStack(spacing: 1) {
      arrow
      RoundedRectangle(cornerRadius: 2.5)
        .strokeBorder(lineWidth: 1.5)
        .frame(width: 16, height: 10)
      arrow.rotationEffect(.degrees(180))
    }
  }

  private var arrow: some View {
    Path { path in
      path.move(to: CGPoint(x: 0.5, y: 3.5))
      path.addLine(to: CGPoint(x: 3, y: 0.5))
      path.addLine(to: CGPoint(x: 5.5, y: 3.5))
      path.closeSubpath()
    }
    .fill()
    .frame(width: 6, height: 4)
  }
}
