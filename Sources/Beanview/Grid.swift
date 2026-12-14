import SwiftUI

struct PhotoGridLayout {
  var square = false
  var spacing: Double { square ? 1.5 : 16 }
  static let inset = 14.0
  let side: Double

  func columns(in available: Double) -> Int {
    let usable = available - 2 * Self.inset
    return max(1, Int((usable + spacing) / (side + spacing)))
  }

  func size(for ratio: Double) -> CGSize {
    if square { return CGSize(width: side, height: side) }
    return CGSize(width: side * min(1, ratio), height: side / max(1, ratio))
  }
}

struct PhotoGrid: View {
  let items: [Media]
  let width: Double
  let square: Bool
  let open: (Media) -> Void

  var body: some View {
    GeometryReader { geo in
      let layout = PhotoGridLayout(square: square, side: width)
      let count = layout.columns(in: geo.size.width)
      let column = GridItem(.fixed(width), spacing: layout.spacing, alignment: .center)
      let overflow = geo.size.width < width + 2 * PhotoGridLayout.inset
      ScrollView(overflow ? [.horizontal, .vertical] : .vertical) {
        LazyVGrid(
          columns: Array(repeating: column, count: count), alignment: .leading,
          spacing: layout.spacing
        ) {
          ForEach(items) { item in
            Tile(item: item, size: layout.size(for: item.ratio), square: square) { open(item) }
          }
        }
        .padding(PhotoGridLayout.inset)
        .frame(minWidth: geo.size.width, alignment: .leading)
      }
      .background(Color(nsColor: .textBackgroundColor))
    }
  }
}

actor Decoder {
  static let shared = Decoder()
  // NSCache supports concurrent reads. Only cache hits run synchronously in the viewer.
  private nonisolated(unsafe) let cache: NSCache<NSURL, CGImage> = {
    let cache = NSCache<NSURL, CGImage>()
    cache.totalCostLimit = 96 * 1024 * 1024
    return cache
  }()

  nonisolated func cached(_ url: URL) -> CGImage? {
    cache.object(forKey: url as NSURL)
  }
  func image(_ url: URL) -> CGImage? {
    if let hit = cached(url) { return hit }
    guard !Task.isCancelled, let image = Preview.load(url) else { return nil }
    cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
    return image
  }
}

private struct Tile: View {
  let item: Media
  let size: CGSize
  let square: Bool
  let open: () -> Void
  @State private var position: Double?
  @State private var image: CGImage?
  private var index: Int { item.scrubReady ? min(9, Int((position ?? 0) * 10)) : 0 }
  private var time: String {
    let seconds = Int(item.duration.rounded())
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
  }
  var body: some View {
    Button(action: open) {
      ZStack {
        Rectangle().fill(.quaternary)
        if let image {
          Image(decorative: image, scale: 1).resizable().aspectRatio(
            contentMode: square ? .fill : .fit)
        } else {
          Image(
            systemName: item.key == "failed"
              ? "exclamationmark.triangle" : item.video ? "film" : "photo"
          )
          .foregroundStyle(.secondary)
        }
      }
      .frame(width: size.width, height: size.height)
      .overlay(alignment: .bottomLeading) {
        if item.video {
          Label(item.duration > 0 ? time : "Video", systemImage: "play.fill")
            .font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 5)).padding(7)
        }
      }
      .overlay(alignment: .bottomLeading) {
        if item.video {
          if item.scrubReady, let position {
            Rectangle().fill(.white).frame(width: position * size.width, height: 3)
          }
        }
      }
      .clipped()
      .contentShape(Rectangle())
      .onContinuousHover { phase in
        guard item.video else { return }
        if case .active(let point) = phase {
          position = max(0, min(1, point.x / size.width))
        } else {
          position = nil
        }
      }
    }
    .accessibilityLabel(item.name)
    .buttonStyle(.plain)
    .help(item.key == "failed" ? "Preview unavailable. Click to open the original." : item.url.path)
    .contextMenu {
      Button(item.video ? "Play Video" : "View Image", action: open)
      Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
    }
    .task(id: item.key + String(index)) {
      guard item.ready else {
        image = nil
        return
      }
      let next = await Decoder.shared.image(Preview.frame(item.key, index))
      if !Task.isCancelled { image = next }
    }
  }
}
