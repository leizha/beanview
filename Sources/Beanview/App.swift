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
      CommandGroup(after: .textEditing) {
        Button("Find by Filename…") { model.findRequest += 1 }
          .keyboardShortcut("f").disabled(model.root == nil)
      }
      CommandGroup(replacing: .newItem) {
        Button("Open Folder…") { model.choose() }.keyboardShortcut("o")
        Button("Refresh") { model.refresh() }.keyboardShortcut("r").disabled(model.root == nil)
      }
    }
  }
}

@MainActor @Observable
final class Browser {
  var findRequest = 0
  var root: URL?
  var tree: Folder?
  var selected: URL? {
    didSet {
      guard let selected, selected != oldValue else { return }
      query = ""
      switching = true
      items = []
      let library = library
      Task { await library.prioritize(selected.path) }
      update()
    }
  }
  var query = "" { didSet { update(debounce: true) } }
  var order = Order.name { didSet { update() } }
  private(set) var preparingPreviews = false
  var items = [Media]() {
    didSet { preparingPreviews = items.contains { $0.key.isEmpty } }
  }
  var switching = false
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
      if debounce && !query.isEmpty { try? await Task.sleep(for: .milliseconds(65)) }
      guard !Task.isCancelled else { return }
      let result = await library.listing(folder, query, order)
      guard !Task.isCancelled else { return }
      if result != items { items = result }
      switching = false
    }
  }
}

struct BrowserView: View {
  @Bindable var model: Browser
  @AppStorage("squarePreviews") private var square = false
  @AppStorage("gridColumns") private var columns = 4
  private let limits = PhotoGridLayout.columnRange

  // Moving right zooms in, so each step removes one column.
  private var zoom: Binding<Double> {
    Binding(
      get: { Double(limits.upperBound - columns) },
      set: { columns = limits.upperBound - Int($0.rounded()) }
    )
  }
  @State private var playing: Media?
  @State private var searchFocus = false
  @FocusState private var sidebarFocused: Bool
  @State private var dropping = false
  @State private var compact = false

  private var subtitle: String {
    guard model.root != nil else { return "" }
    if model.switching || (model.scanning && model.items.isEmpty) { return "Reading folder…" }
    let count = model.items.count
    let label = count == 1 ? "1 item" : "\(count.formatted()) items"
    if model.preparingPreviews { return label + " · Creating previews…" }
    return label
  }

  var body: some View {
    ZStack {
      Group {
        if model.root == nil {
          welcome
        } else {
          browser
        }
      }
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
    .onGeometryChange(for: Bool.self) {
      $0.size.width < 900
    } action: {
      compact = $0
    }
    .dropDestination(for: URL.self) { urls, _ in
      guard playing == nil, let url = urls.first, url.isFileURL,
        url.hasDirectoryPath, url.pathExtension.lowercased() != "photoslibrary"
      else { return false }
      model.open(url)
      return true
    } isTargeted: {
      dropping = $0
    }
    .overlay {
      if dropping && playing == nil {
        RoundedRectangle(cornerRadius: 10).strokeBorder(.tint, lineWidth: 3)
          .padding(5).allowsHitTesting(false)
      }
    }
    .toolbar(playing == nil ? .visible : .hidden, for: .windowToolbar)
    .onChange(of: model.root) { playing = nil }
  }

  private var welcome: some View {
    VStack(spacing: 10) {
      Image(systemName: "photo.stack.fill")
        .font(.system(size: 56, weight: .regular))
        .symbolRenderingMode(.hierarchical).foregroundStyle(.tint)
        .padding(.bottom, 6)
      Text("Beanview").font(.system(size: 26, weight: .semibold))
      Text("Drop a folder here to browse images and videos.")
        .foregroundStyle(.secondary)
      Button("Open Folder…") { model.choose() }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .keyboardShortcut(.defaultAction).padding(.top, 12)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(nsColor: .textBackgroundColor))
  }

  private var browser: some View {
    NavigationSplitView {
      List(selection: $model.selected) {
        if let root = model.root {
          Label(root.lastPathComponent, systemImage: "folder.fill")
            .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            .badge(model.tree?.mediaCount ?? 0).tag(root).help(root.path)
          if let children = model.tree?.children {
            OutlineGroup(children, children: \.children) { folder in
              Label(folder.id.lastPathComponent, systemImage: "folder")
                .lineLimit(1).truncationMode(.middle)
                .badge(folder.mediaCount).tag(folder.id).help(folder.id.path)
            }
          }
        }
      }
      .listStyle(.sidebar)
      .focused($sidebarFocused)
      .task(id: model.root) {
        await Task.yield()
        guard !Task.isCancelled, !searchFocus else { return }
        sidebarFocused = true
      }
      .navigationSplitViewColumnWidth(min: 165, ideal: 215, max: 400)
      .safeAreaInset(edge: .bottom) {
        VStack(spacing: 0) {
          Divider()
          Button {
            model.choose()
          } label: {
            HStack {
              Label("Open Folder…", systemImage: "folder.badge.plus")
              Spacer()
              Text("⌘O").foregroundStyle(.secondary).font(.callout)
            }.frame(height: 30).contentShape(Rectangle())
          }.buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 5)
        }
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
        if model.items.isEmpty {
          if model.switching || model.scanning {
            Color.clear
          } else if !model.query.isEmpty {
            ContentUnavailableView {
              Label("No matches", systemImage: "magnifyingglass")
            } description: {
              Text(
                "Try a different filename in \(model.root?.lastPathComponent ?? "this folder") or its subfolders."
              )
            } actions: {
              Button("Clear Search") {
                model.query = ""
                searchFocus = false
              }
            }
          } else {
            ContentUnavailableView(
              "No images or videos", systemImage: "photo.on.rectangle",
              description: Text("Select another folder or search across all subfolders."))
          }
        } else {
          PhotoGrid(items: model.items, columns: columns, square: square) { item in
            searchFocus = false
            playing = item
          }
          .id(model.selected)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(nsColor: .textBackgroundColor))
      .navigationSubtitle(subtitle)
      .navigationTitle(
        model.query.isEmpty ? model.selected?.lastPathComponent ?? "Beanview" : "Search Results"
      )
      .toolbar {
        if model.root != nil {
          HStack(spacing: 3) {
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
            Divider().frame(height: 16).padding(.horizontal, 5)
            Button {
              columns += 1
            } label: {
              Image(systemName: "minus").font(.caption.weight(.semibold)).frame(
                width: 20, height: 24
              ).contentShape(Rectangle()).accessibilityLabel("Smaller previews")
            }.keyboardShortcut("-").disabled(columns >= limits.upperBound).help("Smaller previews")
            Slider(value: zoom, in: 0...Double(limits.count - 1))
              .controlSize(.small).frame(width: compact ? 64 : 92).accessibilityLabel("Tile size")
              .accessibilityValue("\(columns) per row")
            Button {
              columns -= 1
            } label: {
              Image(systemName: "plus").font(.caption.weight(.semibold)).frame(
                width: 20, height: 24
              ).contentShape(Rectangle()).accessibilityLabel("Larger previews")
            }.keyboardShortcut("=").disabled(columns <= limits.lowerBound).help("Larger previews")
          }.buttonStyle(.plain)
          Menu {
            Picker("Sort by", selection: $model.order) {
              ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
          } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
          }.help("Sort by name or modification date")
        }
      }
      .searchable(
        text: $model.query, isPresented: $searchFocus, placement: .toolbar,
        prompt: "Search \(model.root?.lastPathComponent ?? "files")"
      )
      .onChange(of: model.findRequest) {
        playing = nil
        searchFocus = true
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
