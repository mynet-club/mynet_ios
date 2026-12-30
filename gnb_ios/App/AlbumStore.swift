import Foundation
import Photos
import SQLite3

actor AlbumStore {
  static let shared = AlbumStore()
  private var db: OpaquePointer?
  private let directory: URL?
  init(directory: URL? = nil) { self.directory = directory }
  deinit { sqlite3_close(db) }
  private func execute(_ sql: String) throws {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw AlbumError.space }
  }
  private func open() throws {
    if db != nil { return }
    let fm = FileManager.default
    var dir = try fm.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    ).appendingPathComponent("AlbumBackup", isDirectory: true)
    if let directory = directory { dir = directory }
    try fm.createDirectory(
      at: dir, withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try dir.setResourceValues(values)
    guard sqlite3_open(dir.appendingPathComponent("album.sqlite").path, &db) == SQLITE_OK else {
      sqlite3_close(db)
      db = nil
      throw AlbumError.space
    }
    do {
      try execute(
        "PRAGMA secure_delete=ON; CREATE TABLE IF NOT EXISTS records(k TEXT PRIMARY KEY,v TEXT NOT NULL); CREATE TABLE IF NOT EXISTS receipts(pin TEXT,stamp TEXT,v TEXT NOT NULL,PRIMARY KEY(pin,stamp)); CREATE TABLE IF NOT EXISTS assets(pin TEXT,stamp TEXT,v BLOB NOT NULL,PRIMARY KEY(pin,stamp))"
      )
    } catch {
      sqlite3_close(db)
      db = nil
      throw error
    }
  }
  func put<T: Encodable>(_ key: String, _ obj: T) throws {
    try open()
    let data = try JSONEncoder().encode(obj).base64EncodedString()
    try execute("INSERT OR REPLACE INTO records VALUES ('" + albumDigest(key) + "','" + data + "')")
  }
  func read<T: Decodable>(_ key: String, _ type: T.Type) throws -> T? {
    try open()
    var stmt: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        db, "SELECT v FROM records WHERE k='" + albumDigest(key) + "'", -1, &stmt, nil) == SQLITE_OK
    else { throw AlbumError.space }
    defer { sqlite3_finalize(stmt) }
    let rc = sqlite3_step(stmt)
    if rc == SQLITE_DONE { return nil }
    guard rc == SQLITE_ROW, let raw = sqlite3_column_text(stmt, 0),
      let data = Data(base64Encoded: String(cString: raw))
    else { throw AlbumError.unavailable }
    return try JSONDecoder().decode(type, from: data)
  }
  func remove(_ key: String) throws {
    try open()
    try execute("DELETE FROM records WHERE k='" + albumDigest(key) + "'")
  }
  func clear() throws {
    try open()
    try execute("DELETE FROM records;DELETE FROM receipts;DELETE FROM assets")
  }

  func scan(_ collection: String?, publish: @MainActor ([AlbumItem]) -> Void) async throws
    -> [AlbumItem]
  {
    let options = PHFetchOptions()
    options.includeHiddenAssets = false
    options.predicate = NSPredicate(
      format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue,
      PHAssetMediaType.video.rawValue)
    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    let assets: PHFetchResult<PHAsset>
    if let id = collection {
      guard
        let album = PHAssetCollection.fetchAssetCollections(
          withLocalIdentifiers: [id], options: nil
        ).firstObject
      else { throw AlbumError.permission }
      assets = PHAsset.fetchAssets(in: album, options: options)
    } else {
      assets = PHAsset.fetchAssets(with: options)
    }
    var result = [AlbumItem]()
    for i in 0..<assets.count {
      try Task.checkCancellation()
      result.append(autoreleasepool { AlbumItem(assets.object(at: i)) })
      if i == 99 || (i + 1) % 2000 == 0 { await publish(result) }
    }
    return result
  }
}

extension AlbumStore {
  struct Progress: Codable {
    let remaining: Int
    let errors: [AlbumItem]
    let bytes: Int64
    let task: String
  }
  func resume(_ key: String) throws -> AlbumJob? {
    guard var job = try read(key + "job", AlbumJob.self) else { return nil }
    if let progress = try read(key + "progress", Progress.self), progress.task == job.task,
      progress.remaining <= job.items.count, progress.remaining >= 0
    {
      job.items.removeLast(job.items.count - progress.remaining)
      job.failed = progress.errors
      job.bytes = progress.bytes
    }
    return job
  }
  func checkpoint(_ key: String, _ job: AlbumJob) throws {
    try put(
      key + "progress",
      Progress(remaining: job.items.count, errors: job.failed, bytes: job.bytes, task: job.task))
  }
  func endJob(_ key: String) throws {
    try remove(key + "job")
    try remove(key + "progress")
  }
  func receipt(_ key: String, _ stamp: String, _ value: AlbumReceipt) throws {
    try open()
    let data = try JSONEncoder().encode(value).base64EncodedString()
    guard stamp.allSatisfy({ $0.isHexDigit || ".still".contains($0) }) else {
      throw AlbumError.unavailable
    }
    try execute(
      "INSERT OR REPLACE INTO receipts VALUES ('" + albumDigest(key) + "','" + stamp + "','" + data
        + "')")
  }
  func receipts(_ key: String, visible: Set<String>? = nil) throws -> [String: AlbumReceipt] {
    try open()
    var stmt: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        db, "SELECT stamp,v FROM receipts WHERE pin='" + albumDigest(key) + "'", -1, &stmt, nil)
        == SQLITE_OK
    else { throw AlbumError.space }
    defer { sqlite3_finalize(stmt) }
    var result = [String: AlbumReceipt]()
    while true {
      let rc = sqlite3_step(stmt)
      if rc == SQLITE_DONE { break }
      guard rc == SQLITE_ROW, let first = sqlite3_column_text(stmt, 0),
        let second = sqlite3_column_text(stmt, 1),
        let data = Data(base64Encoded: String(cString: second))
      else { throw AlbumError.unavailable }
      let stamp = String(cString: first)
      if let visible = visible, !visible.contains(String(stamp.prefix(64))) { continue }
      result[stamp] = try JSONDecoder().decode(AlbumReceipt.self, from: data)
    }
    return result
  }
}

extension AlbumStore {
  // Replace only rows whose metadata changed. A cancelled scan must never
  // remove the unvisited portion of the previous library.
  func synchronize(_ key: String, _ assets: [AlbumItem]) throws {
    try open()
    let scope = albumDigest(key)
    try execute(
      "CREATE TEMP TABLE IF NOT EXISTS visible(stamp TEXT PRIMARY KEY);DELETE FROM visible;BEGIN IMMEDIATE"
    )
    do {
      var upsert: OpaquePointer?
      var visible: OpaquePointer?
      defer {
        sqlite3_finalize(upsert)
        sqlite3_finalize(visible)
      }
      guard
        sqlite3_prepare_v2(
          db,
          "INSERT INTO assets(pin,stamp,v) VALUES ('" + scope
            + "',?1,?2) ON CONFLICT(pin,stamp) DO UPDATE SET v=excluded.v WHERE assets.v<>excluded.v",
          -1, &upsert, nil) == SQLITE_OK,
        sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO visible VALUES (?1)", -1, &visible, nil)
          == SQLITE_OK
      else { throw AlbumError.space }
      let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      for item in assets {
        try Task.checkCancellation()
        let data = try encoder.encode(item)
        sqlite3_reset(upsert)
        sqlite3_reset(visible)
        guard sqlite3_bind_text(visible, 1, item.stamp, -1, transient) == SQLITE_OK,
          sqlite3_step(visible) == SQLITE_DONE,
          sqlite3_bind_text(upsert, 1, item.stamp, -1, transient) == SQLITE_OK,
          data.withUnsafeBytes({
            sqlite3_bind_blob(upsert, 2, $0.baseAddress, Int32($0.count), transient)
          }) == SQLITE_OK,
          sqlite3_step(upsert) == SQLITE_DONE
        else { throw AlbumError.space }
      }
      try Task.checkCancellation()
      try execute(
        "DELETE FROM assets WHERE pin='" + scope
          + "' AND stamp NOT IN visible; DELETE FROM receipts WHERE pin='" + scope
          + "' AND substr(stamp,1,64) NOT IN visible;COMMIT")
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }
}
