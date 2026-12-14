import SwiftUI

struct Masonry: View {
  let items: [Media]
  let width: Double
  let open: (Media) -> Void

  private func arrange(_ count: Int, _ size: Double) -> [[Media]] {
    var columns = Array(repeating: [Media](), count: count)
    var heights = Array(repeating: 0.0, count: count)
    for item in items {
      let i = heights.indices.min { heights[$0] < heights[$1] } ?? 0
      columns[i].append(item)
      heights[i] += size / item.ratio + 35
    }
    return columns
  }

  var body: some View {
    GeometryReader { geo in
      let count = max(1, Int((geo.size.width - 16) / (width + 12)))
      let size = max(1, (geo.size.width - 28 - Double(count - 1) * 12) / Double(count))
      let columns = arrange(count, size)
      ScrollView {
        HStack(alignment: .top, spacing: 12) {
          ForEach(columns.indices, id: \.self) { index in
            LazyVStack(spacing: 15) {
              ForEach(columns[index]) { item in
                Tile(item: item, width: size) { open(item) }
              }
            }.frame(width: size)
          }
        }.padding(14)
      }
    }
  }
}

private actor Decoder {
  static let shared = Decoder()
  private let cache = NSCache<NSURL, CGImage>()
  init() { cache.totalCostLimit = 96 * 1024 * 1024 }
  func image(_ url: URL) -> CGImage? {
    if let hit = cache.object(forKey: url as NSURL) { return hit }
    guard !Task.isCancelled, let image = Preview.load(url) else { return nil }
    cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
    return image
  }
}

private struct Tile: View {
  let item: Media
  let width: Double
  let open: () -> Void
  @State private var position: Double?
  @State private var image: CGImage?
  private var index: Int { min(9, Int((position ?? 0) * 10)) }
  private var time: String {
    let seconds = Int(item.duration.rounded())
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
  }
  var body: some View {
    Button(action: open) {
      VStack(alignment: .leading, spacing: 5) {
        ZStack {
          Rectangle().fill(.quaternary)
          if let image {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
          } else {
            Image(
              systemName: item.key == "failed"
                ? "exclamationmark.triangle" : item.video ? "film" : "photo"
            )
            .foregroundStyle(.secondary)
          }
        }
        .frame(width: width, height: width / item.ratio)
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
            if let position { Rectangle().fill(.white).frame(width: position * width, height: 3) }
          }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .onContinuousHover { phase in
          guard item.video else { return }
          if case .active(let point) = phase {
            position = max(0, min(1, point.x / width))
          } else {
            position = nil
          }
        }
        Text(item.name).font(.callout).lineLimit(1).truncationMode(.middle).padding(.horizontal, 2)
      }.frame(width: width, alignment: .leading).contentShape(Rectangle())
    }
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
