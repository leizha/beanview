import CoreServices
import Foundation
import SQLite3

struct Folder: Identifiable, Hashable, Sendable {
  let id: URL
  let children: [Folder]?
  func contains(_ url: URL) -> Bool {
    id == url || children?.contains { $0.contains(url) } == true
  }
}

struct Scan: Sendable {
  var files = [Media]()
  var warning: String?
  mutating func visit(_ url: URL, recursive: Bool = true) throws -> Folder {
    if url.path == Preview.cache.path || url.path.hasPrefix(Preview.cache.path + "/") {
      return Folder(id: url, children: nil)
    }
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]
    var children = [Folder]()
    do {
      let entries = try FileManager.default.contentsOfDirectory(
        at: url, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
      for entry in entries {
        try Task.checkCancellation()
        guard let info = try? entry.resourceValues(forKeys: keys), info.isSymbolicLink != true
        else { continue }
        if info.isDirectory == true {
          if recursive && info.isPackage != true && entry.path != Preview.cache.path {
            children.append(try visit(entry))
          }
        } else if let media = Media.read(entry) {
          files.append(media)
        }
      }
    } catch is CancellationError { throw CancellationError() } catch {
      warning = error.localizedDescription
    }
    children.sort {
      $0.id.lastPathComponent.localizedStandardCompare($1.id.lastPathComponent) == .orderedAscending
    }
    return Folder(id: url, children: children.isEmpty ? nil : children)
  }
}

final class Watcher {
  private var stream: FSEventStreamRef?
  let changed: @Sendable () -> Void
  init(_ root: URL, changed: @escaping @Sendable () -> Void) {
    self.changed = changed
    var context = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil,
      copyDescription: nil)
    let flags = FSEventStreamCreateFlags(
      kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents)
    stream = FSEventStreamCreate(
      nil,
      { _, info, _, _, _, _ in
        if let info { Unmanaged<Watcher>.fromOpaque(info).takeUnretainedValue().changed() }
      }, &context, [root.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
      0.35, flags)
    if let stream {
      FSEventStreamSetExclusionPaths(stream, [Preview.cache.path] as CFArray)
      FSEventStreamSetDispatchQueue(stream, .main)
      FSEventStreamStart(stream)
    }
  }
  deinit {
    if let stream {
      FSEventStreamStop(stream)
      FSEventStreamInvalidate(stream)
      FSEventStreamRelease(stream)
    }
  }
}

final class Database {
  private var db: OpaquePointer?
  struct Problem: LocalizedError {
    let errorDescription: String?
  }
  private var problem: Problem { Problem(errorDescription: String(cString: sqlite3_errmsg(db))) }
  init(_ directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    guard sqlite3_open(directory.appending(path: "index.sqlite").path, &db) == SQLITE_OK else {
      throw problem
    }
    sqlite3_busy_timeout(db, 3000)
    try sql("PRAGMA journal_mode=WAL")
    try sql("PRAGMA synchronous=NORMAL")
    try sql(
      """
      CREATE TABLE IF NOT EXISTS files(
        root TEXT, path TEXT, stamp TEXT, date REAL, video INTEGER,
        hash TEXT, ratio REAL, duration REAL, PRIMARY KEY(root,path))
      """)
  }
  deinit { sqlite3_close(db) }
  func sql(_ query: String, _ values: [String] = [], row: (OpaquePointer) -> Void = { _ in }) throws
  {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      throw problem
    }
    defer { sqlite3_finalize(stmt) }
    for (i, value) in values.enumerated() {
      sqlite3_bind_text(
        stmt, Int32(i + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    while true {
      switch sqlite3_step(stmt) {
      case SQLITE_ROW: row(stmt)
      case SQLITE_DONE: return
      default: throw problem
      }
    }
  }
  func cached(_ root: String) throws -> [URL: Media] {
    var result = [URL: Media]()
    try sql(
      "SELECT path, stamp, date, video, hash, ratio, duration FROM files WHERE root=?", [root]
    ) { stmt in
      func string(_ i: Int32) -> String { String(cString: sqlite3_column_text(stmt, i)) }
      let url = URL(filePath: string(0), directoryHint: .notDirectory)
      var m = Media(
        url: url, stamp: string(1), date: sqlite3_column_double(stmt, 2),
        video: sqlite3_column_int(stmt, 3) != 0, key: string(4),
        ratio: sqlite3_column_double(stmt, 5), duration: sqlite3_column_double(stmt, 6))
      if !m.ready || !FileManager.default.fileExists(atPath: Preview.frame(m.key, 0).path) {
        m.key = ""
      } else if m.video {
        m.scrubReady = (1..<10).allSatisfy {
          FileManager.default.fileExists(atPath: Preview.frame(m.key, $0).path)
        }
      }
      result[url] = m
    }
    return result
  }
  func save(_ root: String, _ item: Media) throws {
    try sql(
      "INSERT OR REPLACE INTO files VALUES(?,?,?,?,?,?,?,?)",
      [
        root, item.url.path, item.stamp, String(item.date), item.video ? "1" : "0", item.key,
        String(item.ratio), String(item.duration),
      ])
  }
}

enum Order: String, CaseIterable {
  case name = "Name (A–Z)"
  case reverse = "Name (Z–A)"
  case newest = "Newest first"
  case oldest = "Oldest first"
}

actor Library {
  private var database: Database?
  private var files = [URL: Media]()
  private var posters = [Media]()
  private var scrubs = [Media]()
  private var background = [Media]()
  private var root = ""
  private var priority = ""
  private var lastFilter: (URL, String, Order)?
  private var sortedURLs = [URL]()
  // Keep blocking file reads and child-process waits off Swift's cooperative executor.
  private static let pool: OperationQueue = {
    let pool = OperationQueue()
    pool.name = "Beanview previews"
    pool.qualityOfService = .utility
    pool.maxConcurrentOperationCount = max(
      2, min(6, ProcessInfo.processInfo.activeProcessorCount / 2))
    return pool
  }()
  private var workers = [URL: BlockOperation]()
  private var activeScrubs = 0
  let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

  func reconcile(_ directory: URL, _ scan: Scan, partial: Bool = false) throws {
    if database == nil { database = try Database(Preview.cache) }
    guard let database else { return }
    let path = directory.path
    let prior = root == path ? files : try database.cached(path)
    var next = partial ? prior : [URL: Media]()
    try database.sql("BEGIN IMMEDIATE")
    do {
      for m in scan.files {
        try Task.checkCancellation()
        if let old = prior[m.url], old.stamp == m.stamp, old.key != "failed" {
          next[m.url] = old
        } else {
          next[m.url] = m
          try database.save(path, m)
        }
      }
      for url in prior.keys where next[url] == nil {
        try database.sql("DELETE FROM files WHERE root=? AND path=?", [path, url.path])
      }
      try database.sql("COMMIT")
    } catch {
      try? database.sql("ROLLBACK")
      throw error
    }
    lastFilter = nil
    files = next
    root = path
    prioritize(priority.isEmpty ? path : priority)
  }

  func prioritize(_ path: String) {
    priority = path
    posters.removeAll(keepingCapacity: true)
    scrubs.removeAll(keepingCapacity: true)
    background.removeAll(keepingCapacity: true)
    for m in files.values where workers[m.url] == nil {
      enqueue(m)
    }
    posters.sort { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
    pump()
  }

  private func enqueue(_ m: Media) {
    guard m.key.isEmpty || (m.video && m.ready && !m.scrubReady) else { return }
    if m.url.deletingLastPathComponent().path != priority {
      background.append(m)
    } else if m.ready {
      scrubs.append(m)
    } else {
      posters.append(m)
    }
  }

  private func next() -> Media? {
    // Keep scrub previews progressing even in folders with thousands of videos.
    if activeScrubs == 0, let scrub = scrubs.popLast() { return scrub }
    return posters.popLast() ?? scrubs.popLast() ?? background.popLast()
  }

  private func pump() {
    while workers.count < Self.pool.maxConcurrentOperationCount, let m = next() {
      let job = BlockOperation()
      if m.ready { activeScrubs += 1 }
      job.addExecutionBlock { [weak job, weak self] in
        guard let job, let self, !job.isCancelled else { return }
        let result = try? Preview.make(m, posterOnly: !m.ready, cancelled: { job.isCancelled })
        if !job.isCancelled {
          Task { await self.finish(m, result) }
        }
      }
      workers[m.url] = job
      Self.pool.addOperation(job)
    }
  }

  private func finish(_ original: Media, _ result: Media?) {
    workers[original.url] = nil
    if original.ready { activeScrubs -= 1 }
    defer { pump() }
    guard var current = files[original.url] else { return }
    guard current.stamp == original.stamp else {
      enqueue(current)
      return
    }
    if let result {
      current = result
      enqueue(result)
    } else if !original.ready {
      current.key = "failed"
    }
    files[current.url] = current
    do { try database?.save(root, current) } catch {
      NSLog("Beanview: %@", error.localizedDescription)
    }
    updates.continuation.yield()
  }
  func stop() {
    posters.removeAll()
    scrubs.removeAll()
    background.removeAll()
    files.removeAll()
    for job in workers.values { job.cancel() }
    workers.removeAll()
    updates.continuation.finish()
  }

  func listing(_ folder: URL, _ query: String, _ order: Order) -> [Media] {
    let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if let lastFilter, lastFilter == (folder, query, order) {
      return sortedURLs.compactMap { files[$0] }
    }
    let result = files.values.filter {
      text.isEmpty
        ? $0.url.deletingLastPathComponent().path == folder.path
        : $0.name.localizedStandardContains(text)
    }.sorted {
      if $0.date != $1.date {
        if order == .newest { return $0.date > $1.date }
        if order == .oldest { return $0.date < $1.date }
      }
      let cmp = $0.name.localizedStandardCompare($1.name)
      if cmp == .orderedSame { return $0.url.path < $1.url.path }
      return cmp == (order == .reverse ? .orderedDescending : .orderedAscending)
    }
    lastFilter = (folder, query, order)
    sortedURLs = result.map(\.url)
    return result
  }
}
