import AVKit
import SwiftUI

struct MediaViewer: View {
  let item: Media
  let nearby: [URL]
  let navigate: (Int) -> Bool
  let close: () -> Void
  @State private var heldArrow: UInt16?
  @State private var lastMove: ContinuousClock.Instant?
  @State private var monitor: Any?
  @State private var showControls = true
  @State private var hideTask: Task<Void, Never>?
  @State private var hoveringButton = false

  private func reveal() {
    showControls = true
    hideTask?.cancel()
    hideTask = Task {
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled, !hoveringButton else { return }
      withAnimation(.easeOut(duration: 0.18)) { showControls = false }
    }
  }

  var body: some View {
    ViewerContent(item: item, held: heldArrow != nil, lastMove: lastMove)
      .id(item.url)
      .task(id: item.url) {
        await Task.yield()
        for url in nearby {
          guard !Task.isCancelled else { return }
          _ = await Decoder.shared.image(url)
        }
      }
      .onChange(of: item.url) { reveal() }
      .onReceive(
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
      ) { _ in
        heldArrow = nil
      }
      .overlay(alignment: .top) {
        Button(action: close) {
          Label(item.name, systemImage: "chevron.left")
            .font(.callout.weight(.medium))
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 11).frame(height: 26)
            .background(.black.opacity(0.72), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back to browsing")
        .help("Back to browsing (Esc)")
        .onHover {
          hoveringButton = $0
          reveal()
        }
        .opacity(showControls ? 1 : 0)
        .allowsHitTesting(showControls)
        .padding(.top, 8).padding(.horizontal, 90)
      }
      .onContinuousHover { phase in
        if case .active = phase { reveal() }
      }
      .environment(\.colorScheme, .dark)
      .foregroundStyle(.white)
      .onAppear {
        reveal()
        // Native transport controls can take first responder, including during a seek.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
          if event.type == .keyUp {
            guard heldArrow == event.keyCode else { return event }
            heldArrow = nil
            return nil
          }
          guard event.window == NSApp.keyWindow, event.window?.attachedSheet == nil,
            event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
          else { return event }
          switch event.keyCode {
          case 53: close()
          case 123, 124:
            if navigate(event.keyCode == 123 ? -1 : 1) {
              heldArrow = event.keyCode
              lastMove = .now
            }
          default: return event
          }
          return nil
        }
      }
      .onDisappear {
        hideTask?.cancel()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
      }
  }
}

// Separate original decodes from the thumbnail queue. A running ImageIO decode
// cannot be interrupted, so serialize them and skip cancelled requests on entry.
private actor OriginalDecoder {
  static let shared = OriginalDecoder()
  func load(_ url: URL, size: Int) -> CGImage? {
    guard !Task.isCancelled else { return nil }
    return Preview.load(url, size: size)
  }
}

private struct ViewerContent: View {
  let item: Media
  let held: Bool
  let lastMove: ContinuousClock.Instant?
  @Environment(\.displayScale) private var scale
  @State private var poster: CGImage?
  @State private var image: CGImage?
  @State private var player: AVPlayer?
  @State private var videoVisible = false
  @State private var failed = false

  private var posterURL: URL? {
    item.ready ? Preview.frame(item.key, 0) : nil
  }

  var body: some View {
    GeometryReader { geometry in
      ZStack {
        Color.black
        if let player {
          MovieSurface(player: player, ready: $videoVisible)
        }
        if failed {
          ContentUnavailableView(
            item.video ? "Can’t play this video" : "Can’t display this image",
            systemImage: "exclamationmark.triangle",
            description: Text("The file may be unavailable or in an unsupported format."))
        } else if !videoVisible {
          if let frame = image ?? poster ?? posterURL.flatMap(Decoder.shared.cached) {
            Image(decorative: frame, scale: scale).resizable().scaledToFit()
              .accessibilityLabel(item.name)
          } else {
            ProgressView()
          }
        }
      }
      .task(id: posterURL) {
        guard let posterURL else { return }
        let result = await Decoder.shared.image(posterURL)
        if !Task.isCancelled { poster = result }
      }
      .task(id: held) {
        guard !held else { return }
        if let lastMove {
          try? await Task.sleep(
            until: lastMove.advanced(by: .milliseconds(150)), clock: .continuous)
        }
        guard !Task.isCancelled else { return }
        if item.video {
          await play()
        } else {
          let size = max(geometry.size.width, geometry.size.height) * scale
          let result = await OriginalDecoder.shared.load(item.url, size: max(4096, Int(size)))
          guard !Task.isCancelled else { return }
          image = result
          failed = result == nil
        }
      }
      .onDisappear {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
      }
    }
  }

  private func play() async {
    let asset = AVURLAsset(url: item.url)
    guard (try? await asset.load(.isPlayable)) == true else {
      failed = true
      return
    }
    guard !Task.isCancelled else { return }
    let movie = AVPlayerItem(asset: asset)
    let playback = AVPlayer(playerItem: movie)
    player = playback
    playback.play()
    for await status in movie.publisher(for: \.status, options: [.initial, .new]).values {
      if status == .failed {
        playback.pause()
        failed = true
        break
      }
    }
  }
}

private struct MovieSurface: NSViewRepresentable {
  let player: AVPlayer
  @Binding var ready: Bool

  final class Coordinator {
    var observation: NSKeyValueObservation?
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> AVPlayerView {
    let view = AVPlayerView()
    view.controlsStyle = .floating
    view.showsFullScreenToggleButton = false
    view.videoGravity = .resizeAspect
    view.player = player
    context.coordinator.observation = view.observe(\.isReadyForDisplay, options: [.initial, .new]) {
      _, change in
      guard change.newValue == true else { return }
      Task { @MainActor in ready = true }
    }
    return view
  }

  func updateNSView(_ view: AVPlayerView, context: Context) {
    if view.player !== player { view.player = player }
  }
}
