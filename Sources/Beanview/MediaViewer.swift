import AVKit
import SwiftUI

struct MediaViewer: View {
  let item: Media
  let navigate: (Int) -> Void
  let close: () -> Void
  @State private var player: AVPlayer?
  @State private var image: CGImage?
  @State private var failed = false
  @State private var monitor: Any?
  @Environment(\.displayScale) private var scale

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
    GeometryReader { geometry in
      ZStack {
        Color.black
        if failed {
          ContentUnavailableView(
            item.video ? "Can’t play this video" : "Can’t display this image",
            systemImage: "exclamationmark.triangle",
            description: Text("The file may be unavailable or in an unsupported format."))
        } else if let player {
          MovieSurface(player: player)
        } else if let image {
          Image(decorative: image, scale: scale).resizable().scaledToFit()
        } else {
          ProgressView()
        }
      }
      .task {
        if item.video {
          await play()
        } else {
          let size = max(geometry.size.width, geometry.size.height) * scale
          let target = max(4096, Int(size))
          let result = await Task.detached(priority: .userInitiated) { [url = item.url] in
            Preview.load(url, size: target)
          }.value
          guard !Task.isCancelled else { return }
          image = result
          failed = result == nil
        }
      }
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
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        guard event.window == NSApp.keyWindow, event.window?.attachedSheet == nil,
          event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        else { return event }
        switch event.keyCode {
        case 53: close()
        case 123: navigate(-1)
        case 124: navigate(1)
        default: return event
        }
        return nil
      }
    }
    .onDisappear {
      hideTask?.cancel()
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      player?.pause()
      player?.replaceCurrentItem(with: nil)
      player = nil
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

  func makeNSView(context: Context) -> AVPlayerView {
    let view = AVPlayerView()
    view.controlsStyle = .floating
    view.showsFullScreenToggleButton = false
    view.videoGravity = .resizeAspect
    view.player = player
    return view
  }

  func updateNSView(_ view: AVPlayerView, context: Context) {
    if view.player !== player { view.player = player }
  }
}
