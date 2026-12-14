import CryptoKit
import Darwin
import Foundation
import ImageIO

struct Media: Identifiable, Hashable, Sendable {
  let url: URL
  let stamp: String
  let date: Double
  let video: Bool
  var key = ""
  var ratio = 1.4
  var duration = 0.0
  var scrubReady = false
  var id: URL { url }
  var name: String { url.lastPathComponent }
  var ready: Bool { key.count == 64 }
  static func read(_ url: URL) -> Media? {
    let ext = url.pathExtension.lowercased()
    let video = movies.contains(ext)
    guard video || images.contains(ext),
      let a = try? FileManager.default.attributesOfItem(atPath: url.path),
      a[.type] as? FileAttributeType == .typeRegular,
      let date = a[.modificationDate] as? Date, let size = a[.size]
    else { return nil }
    let time = date.timeIntervalSince1970
    return Media(
      url: url, stamp: "\(time)-\(size)-\(a[.systemFileNumber] ?? 0)", date: time, video: video)
  }
  static let movies = Set(
    "mov mp4 m4v avi mkv mpg mpeg webm mts m2ts wmv flv 3gp ts ogv vob".split(separator: " ").map(
      String.init))
  static let images = Set(
    "jpg jpeg jpe jfif heic heif png gif bmp tiff tif webp avif dng raw cr2 cr3 arw nef raf orf rw2 psd ico jxl svg"
      .split(separator: " ").map(String.init))
}

enum Preview {
  static let cache = URL.cachesDirectory.appending(path: "Beanview", directoryHint: .isDirectory)
  static func frame(_ key: String, _ index: Int) -> URL {
    cache.appending(path: "v1/\(key.prefix(2))/\(key)/\(index).jpg")
  }

  static func load(_ url: URL, size: Int = 640) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(
      source, 0,
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: size,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
      ] as CFDictionary)
  }

  enum Failure: Error { case invalid, timedOut }
  static func run(
    _ name: String, _ args: [String], timeout: Duration = .seconds(45),
    cancelled: () -> Bool = { Task.isCancelled }
  ) throws -> String {
    let p = Process()
    let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(
      String.init)
    guard
      let path = (["/opt/homebrew/bin", "/usr/local/bin"] + paths).map({ $0 + "/" + name }).first(
        where: FileManager.default.isExecutableFile)
    else { throw Failure.invalid }
    p.executableURL = URL(filePath: path)
    p.arguments = ["-v", "error"] + args
    // Only ffprobe produces output we consume. Keep its small result off a
    // pipe so waiting on the child never blocks cancellation or the deadline.
    let output = URL.temporaryDirectory.appending(path: UUID().uuidString)
    if name == "ffprobe" {
      try Data().write(to: output, options: .withoutOverwriting)
      p.standardOutput = try FileHandle(forWritingTo: output)
    } else {
      p.standardOutput = FileHandle.nullDevice
    }
    defer { if name == "ffprobe" { try? FileManager.default.removeItem(at: output) } }
    p.standardError = FileHandle.nullDevice
    p.standardInput = FileHandle.nullDevice
    try p.run()
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while p.isRunning {
      let stopped = cancelled()
      if stopped || ContinuousClock.now >= deadline {
        p.terminate()
        for _ in 0..<10 where p.isRunning { Thread.sleep(forTimeInterval: 0.02) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        p.waitUntilExit()
        if stopped { throw CancellationError() }
        throw Failure.timedOut
      }
      Thread.sleep(forTimeInterval: 0.01)
    }
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw Failure.invalid }
    guard name == "ffprobe" else { return "" }
    let data = try Data(contentsOf: output)
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func make(
    _ file: Media, posterOnly: Bool = false,
    cancelled: () -> Bool = { Task.isCancelled }
  ) throws -> Media {
    func check() throws {
      if cancelled() { throw CancellationError() }
    }
    try check()
    var item = file
    if !file.ready {
      let input = try FileHandle(forReadingFrom: file.url)
      defer { try? input.close() }
      var hash = SHA256()
      while let bytes = try input.read(upToCount: 1024 * 1024), !bytes.isEmpty {
        try check()
        hash.update(data: bytes)
      }
      item.key = hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    let folder = frame(item.key, 0).deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let path = file.url.path
    if file.video && !file.ready {
      let value = try run(
        "ffprobe", ["-protocol_whitelist", "file", "-show_entries", "format=duration",
                    "-of", "csv=p=0", path], cancelled: cancelled)
      if let seconds = Double(value), seconds.isFinite, seconds > 0 { item.duration = seconds }
    }
    let count = file.video && !posterOnly ? 10 : 1
    for i in 0..<count {
      try check()
      let dest = frame(item.key, i)
      if !fm.fileExists(atPath: dest.path) {
        let tmp = folder.appending(path: UUID().uuidString + ".jpg")
        defer { try? fm.removeItem(at: tmp) }
        if !file.video, let image = load(file.url),
          let writer = CGImageDestinationCreateWithURL(
            tmp as CFURL, "public.jpeg" as CFString, 1, nil)
        {
          CGImageDestinationAddImage(
            writer, image, [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary)
          guard CGImageDestinationFinalize(writer) else { throw Failure.invalid }
        } else {
          let seek = file.video ? ["-ss", String(item.duration * Double(i) / 10)] : []
          _ = try run(
            "ffmpeg",
            ["-y", "-threads", "2", "-filter_threads", "1"] + seek + [
              "-protocol_whitelist", "file", "-i", path, "-map", "0:v:0", "-frames:v", "1", "-vf",
              "scale='min(640,iw)':'min(640,ih)':force_original_aspect_ratio=decrease", "-threads",
              "1", "-q:v", "3",
              tmp.path,
            ], cancelled: cancelled)
          if i > 0 && !fm.fileExists(atPath: tmp.path) {
            try fm.copyItem(at: frame(item.key, i - 1), to: tmp)
          }
        }
        try check()
        guard Media.read(file.url)?.stamp == file.stamp else { throw Failure.invalid }
        try Data(contentsOf: tmp).write(to: dest, options: .atomic)
      }
    }
    guard let image = load(frame(item.key, 0)), Media.read(file.url)?.stamp == file.stamp else {
      throw Failure.invalid
    }
    item.ratio = Double(image.width) / Double(image.height)
    item.scrubReady = count == 10
    return item
  }
}
