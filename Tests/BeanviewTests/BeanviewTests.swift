import Foundation
import Testing

@testable import Beanview

@Test func previewAndIndex() throws {
  let temp = FileManager.default.temporaryDirectory.appending(
    path: UUID().uuidString, directoryHint: .isDirectory
  ).resolvingSymlinksInPath()
  let sub = temp.appending(path: "Sub", directoryHint: .isDirectory)
  try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: temp) }
  let image = sub.appending(path: "Image 2.png")
  _ = try Preview.run(
    "ffmpeg", ["-f", "lavfi", "-i", "color=red:size=1600x800", "-frames:v", "1", image.path])
  let copy = temp.appending(path: "Image 10.png")
  try FileManager.default.copyItem(at: image, to: copy)
  var scan = Scan()
  let tree = try scan.visit(temp)
  #expect(tree.children?.count == 1)
  #expect(tree.mediaCount == 1)
  #expect(tree.children?.first?.mediaCount == 1)
  #expect(scan.files.count == 2)
  let a = try Preview.make(scan.files[0])
  let b = try Preview.make(scan.files[1])
  #expect(a.key == b.key)
  let thumb = try #require(Preview.load(Preview.frame(a.key, 0), size: 2000))
  #expect(thumb.width == 640 && thumb.height == 320)
  let db = try Database(temp)
  try db.save(temp.path, a)
  let cached = try db.cached(temp.path)
  #expect(cached[a.url] == a)
}

@Test func videoFrames() throws {
  let video = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
  defer { try? FileManager.default.removeItem(at: video) }
  _ = try Preview.run(
    "ffmpeg", ["-f", "lavfi", "-i", "testsrc2=size=720x900:rate=10", "-t", "2", video.path])
  // Unique bytes force a cold cache without deleting any existing previews.
  let handle = try FileHandle(forWritingTo: video)
  try handle.seekToEnd()
  try handle.write(contentsOf: Data(UUID().uuidString.utf8))
  try handle.close()
  let poster = try Preview.make(#require(Media.read(video)), posterOnly: true)
  let directory = Preview.frame(poster.key, 0).deletingLastPathComponent()
  defer { try? FileManager.default.removeItem(at: directory) }
  #expect(poster.ready && !poster.scrubReady)
  #expect(!FileManager.default.fileExists(atPath: Preview.frame(poster.key, 1).path))
  let db = try Database(directory)
  try db.save("test", poster)
  let resumed = try #require(db.cached("test")[video])
  #expect(resumed == poster)
  let m = try Preview.make(resumed)
  #expect(m.scrubReady && m.key == poster.key)
  #expect(try db.cached("test")[video]?.scrubReady == true)
  #expect(m.duration == 2)
  var frames = Set<Data>()
  for i in 0..<10 {
    let url = Preview.frame(m.key, i)
    let frame = try #require(Preview.load(url, size: 2000))
    #expect(frame.height == 640)
    frames.insert(try Data(contentsOf: url))
  }
  #expect(frames.count == 10)
}

@Test func browsing() async throws {
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  let library = Library()
  var scan = Scan()
  for (name, date) in [("Shot 10.jpg", 1.0), ("Shot 2.jpg", 2.0), ("Nested/Shot 1.jpg", 3.0)] {
    let item = Media(
      url: root.appending(path: name, directoryHint: .notDirectory), stamp: "test", date: date,
      video: false, key: "failed")
    scan.files.append(item)
  }
  try await library.reconcile(root, scan)
  let direct = await library.listing(root, "", .name)
  #expect(direct.map(\.name) == ["Shot 2.jpg", "Shot 10.jpg"])
  let nested = root.appending(path: "Nested", directoryHint: .isDirectory)
  await library.prioritize(nested.path)
  let child = await library.listing(nested, "", .name)
  #expect(child.map(\.name) == ["Shot 1.jpg"])
  await library.prioritize(root.path)
  let all = await library.listing(root, "shot", .newest)
  #expect(all.map(\.name) == ["Shot 1.jpg", "Shot 2.jpg", "Shot 10.jpg"])
  try await library.reconcile(root, Scan())
  let empty = await library.listing(root, "shot", .newest)
  #expect(empty.isEmpty)
  let cleared = await library.listing(nested, "", .name)
  #expect(cleared.isEmpty)
  await library.stop()
}

@Test @MainActor func playbackNavigation() {
  let browser = Browser()
  let video = Media(url: URL(filePath: "/test/b.mp4"), stamp: "1", date: 0, video: true)
  let image = Media(url: URL(filePath: "/test/a.jpg"), stamp: "1", date: 1, video: false)
  browser.items = [video, image]
  #expect(browser.neighbor(of: video.url, offset: -1) == nil)
  #expect(browser.neighbor(of: video.url, offset: 1) == image)
  #expect(browser.neighbor(of: image.url, offset: -1) == video)
  #expect(browser.neighbor(of: image.url, offset: 1) == nil)
  browser.items.reverse()
  #expect(browser.neighbor(of: image.url, offset: 1) == video)
  browser.items = [image]
  #expect(browser.neighbor(of: image.url, offset: 1) == nil)
}

@Test func gridFillsWidthAtEveryZoomLevel() {
  for square in [false, true] {
    for count in PhotoGridLayout.columnRange {
      var previous = 0.0
      for width in [320.0, 721.5, 904, 1379, 2048] {
        let layout = PhotoGridLayout(width: width, columns: count, square: square)
        let row = layout.side * Double(count) + layout.spacing * Double(count - 1)
        #expect(abs(row + 2 * PhotoGridLayout.inset - width) < 0.0001)
        #expect(layout.side > previous)
        previous = layout.side
      }
    }
  }
}

@Test func originalProportions() {
  let layout = PhotoGridLayout(width: 992, columns: 5, square: false)
  #expect(layout.size(for: 0.75) == CGSize(width: 135, height: 180))
  #expect(layout.size(for: 4.0 / 3) == CGSize(width: 180, height: 135))
  #expect(layout.size(for: 1) == CGSize(width: 180, height: 180))
}

@Test @MainActor func neighboringPreviews() {
  let browser = Browser()
  browser.items = (0..<13).map { i in
    Media(
      url: URL(filePath: "/test/\(i).mp4"), stamp: "1", date: 0, video: true,
      key: String(format: "%064d", i))
  }
  let middle = browser.items[6].url
  let frames = [7, 5, 8, 4, 9, 3, 10, 2, 11, 1].map { Preview.frame(browser.items[$0].key, 0) }
  #expect(browser.nearbyPosters(for: middle) == frames)
  browser.items[7].key = ""
  #expect(browser.nearbyPosters(for: middle) == Array(frames.dropFirst()))
  browser.items.removeFirst(6)
  #expect(browser.neighbor(of: middle, offset: -1) == nil)
  #expect(browser.nearbyPosters(for: middle).count == 4)
}

@Test func squarePhotoColumns() {
  let layout = PhotoGridLayout(width: 934, columns: 5, square: true)
  for ratio in [0.5, 1, 2] {
    #expect(layout.size(for: ratio) == CGSize(width: 180, height: 180))
  }
}

@Test func previewProcessLimits() throws {
  let args = ["-re", "-f", "lavfi", "-i", "color=size=16x16", "-t", "5", "-f", "null", "-"]
  #expect(throws: Preview.Failure.timedOut) {
    try Preview.run("ffmpeg", args, timeout: .milliseconds(80))
  }
  #expect(throws: CancellationError.self) {
    try Preview.run("ffmpeg", args, cancelled: { true })
  }
}

@Test func rescanRepairsMissingPoster() async throws {
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let url = root.appending(path: "poster.png")
  _ = try Preview.run("ffmpeg", ["-f", "lavfi", "-i", "color=size=64x64", "-frames:v", "1", url.path])
  let handle = try FileHandle(forWritingTo: url)
  try handle.seekToEnd()
  try handle.write(contentsOf: Data(UUID().uuidString.utf8))
  try handle.close()
  let media = try #require(Media.read(url))
  let poster = try Preview.make(media)
  let frame = Preview.frame(poster.key, 0)
  defer { try? FileManager.default.removeItem(at: frame.deletingLastPathComponent()) }
  let db = try Database(root)
  try db.save(root.path, poster)
  let library = Library(cacheDirectory: root)
  try await library.reconcile(root, Scan(), partial: true)
  #expect(await library.listing(root, "", .name).isEmpty)
  #expect(try db.cached(root.path)[url]?.ready == true)
  let scan = Scan(files: [media])
  try await library.reconcile(root, scan)
  #expect(await library.listing(root, "", .name).first?.ready == true)
  try FileManager.default.removeItem(at: frame)
  try await library.reconcile(root, scan)
  for _ in 0..<100 {
    if await library.listing(root, "", .name).first?.ready == true { break }
    try await Task.sleep(for: .milliseconds(20))
  }
  #expect(Preview.load(frame) != nil)
  await library.stop()
}
