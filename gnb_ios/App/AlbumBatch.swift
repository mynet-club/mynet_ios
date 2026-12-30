import Foundation

// One receipt can cover several resources. Keep its resources together and
// deduplicate the actual upload across the page. No automatic retry of enqueue.
struct AlbumUpload {
  let id: String
  let digest: String
  let size: Int64
}

struct AlbumTimings {
  var preparation = 0.0
  var check = 0.0
  var send = 0.0
  var verify = 0.0
  var submittedBytes: Int64 = 0
  var sessions = 0

  var summary: String {
    String(format: "准备 %.1fs · 查重 %.1fs · 传输 %.1fs · 复核 %.1fs · %d 批",
           preparation, check, send, verify, sessions)
  }
}

enum AlbumBatch {
  static let maxItems = 8
  static let maxDigests = 32  // photo-check protocol limit
  static let softBytes: Int64 = 32 * 1024 * 1024

  static func pollDelay(_ attempt: Int) -> UInt64 {
    UInt64([80, 160, 320, 500][min(max(attempt, 0), 3)]) * 1_000_000
  }

  @MainActor
  static func upload(
    _ files: [AlbumUpload], reserve: Int64, timings: inout AlbumTimings,
    check: ([String]) async throws -> (Int64, [Bool]),
    send: ([String]) async throws -> Void
  ) async throws {
    var seen = Set<String>()
    let unique = files.filter { seen.insert($0.digest).inserted }
    guard !unique.isEmpty else { return }
    for offset in stride(from: 0, to: unique.count, by: maxDigests) {
      try Task.checkCancellation()
      let page = unique[offset..<min(offset + maxDigests, unique.count)]
      let start = ProcessInfo.processInfo.systemUptime
      let (available, present) = try await check(page.map(\.digest))
      timings.check += ProcessInfo.processInfo.systemUptime - start
      guard present.count == page.count else { throw AlbumError.disconnected }
      let missing = zip(page, present).compactMap { $0.1 ? nil : $0.0 }
      if missing.isEmpty { continue }
      var bytes: Int64 = 0
      for file in missing {
        guard file.size > 0, available >= reserve, available - reserve - bytes >= file.size
        else { throw AlbumError.space }
        bytes += file.size
      }
      try Task.checkCancellation()
      let sending = ProcessInfo.processInfo.systemUptime
      try await send(missing.map(\.id))
      let sent = ProcessInfo.processInfo.systemUptime
      timings.send += sent - sending
      timings.sessions += 1
      timings.submittedBytes += bytes
      try Task.checkCancellation()
      let (_, confirmed) = try await check(missing.map(\.digest))
      timings.verify += ProcessInfo.processInfo.systemUptime - sent
      guard confirmed.count == missing.count, confirmed.allSatisfy({ $0 })
      else { throw AlbumError.unavailable }
    }
  }
}
