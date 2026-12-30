import Foundation

@main struct AlbumStoreTest {
  static func main() async throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/New_York")!
    let dayStart = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8))!
    let midnight = AlbumPolicy.todayEnd(dayStart, calendar: calendar)!
    precondition(midnight.timeIntervalSince(dayStart) == 23 * 3600)
    var once = AlbumPolicy()
    once.stopAt = midnight
    let saved = try JSONDecoder().decode(AlbumPolicy.self, from: JSONEncoder().encode(once))
    precondition(saved.active(at: midnight.addingTimeInterval(-1)) && !saved.active(at: midnight))
    precondition(AlbumPolicy().active(at: midnight))
    for mask in 0..<32 {
      let allowed = AlbumPolicy.permitsBackup(
        connected: mask & 1 != 0, wifi: mask & 2 != 0, cellular: mask & 4 != 0,
        expensive: mask & 8 != 0, constrained: mask & 16 != 0)
      precondition(allowed == (mask == 3))
    }
    var legacy =
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(AlbumPolicy())) as! [String: Any]
    legacy["cellular"] = true
    let migrated = try JSONDecoder().decode(
      AlbumPolicy.self, from: JSONSerialization.data(withJSONObject: legacy))
    let stored =
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(migrated)) as! [String: Any]
    precondition(stored["cellular"] == nil)
    print("Wi-Fi policy matrix and legacy policy migration passed")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = AlbumStore(directory: dir)
    let list = try (0..<10000).map { n in
      let json: [String: Any] = [
        "id": String(n), "stamp": albumDigest(String(n)), "version": 1, "video": false,
        "screen": false, "recording": false, "live": false, "favorite": false,
      ]
      return try JSONDecoder().decode(
        AlbumItem.self, from: JSONSerialization.data(withJSONObject: json))
    }
    let start = Date()
    try await db.synchronize("A", list)
    let incremental = Date()
    try await db.synchronize("A", Array(list.dropFirst()))
    print(
      "10k metadata index", incremental.timeIntervalSince(start), "incremental",
      Date().timeIntervalSince(incremental))
    let first = list[0]
    let r = AlbumReceipt(hashes: [albumDigest("image")], bytes: 10, time: Date())
    try await db.receipt("A", first.stamp, r)
    try await db.receipt("B", first.stamp, r)
    try await db.synchronize("A", [])
    let a = try await db.receipts("A")
    let b = try await db.receipts("B")
    precondition(a.isEmpty && b.count == 1)
    var job = AlbumJob(policy: AlbumPolicy(), items: Array(list.prefix(3)), total: 3)
    try await db.put("Ajob", job)
    job.failed.append(job.items.removeLast())
    job.bytes = 10
    try await db.checkpoint("A", job)
    let restart = AlbumStore(directory: dir)
    let loaded = try await restart.resume("A")
    precondition(loaded?.items.count == 2 && loaded?.failed.count == 1 && loaded?.bytes == 10)
    // A stale checkpoint must not shorten a newly confirmed batch.
    var fresh = AlbumJob(policy: AlbumPolicy(), items: Array(list.prefix(5)), total: 5)
    fresh.automatic = true
    fresh.policy.limited = [first.id]
    fresh.policy.filter.nearby = .init(latitude: 35, longitude: 140)
    try await restart.put("Ajob", fresh)
    let untouched = try await db.resume("A")
    precondition(
      untouched?.items.count == 5 && untouched?.failed.isEmpty == true && untouched?.bytes == 0)
    precondition(
      untouched?.policy.limited == [first.id] && untouched?.policy.filter == fresh.policy.filter)
    let other = try await db.resume("B")
    precondition(other == nil)
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await db.synchronize("B", [])
    }
    do {
      try await cancelled.value
      preconditionFailure("Expected cancellation")
    } catch is CancellationError {}
    let afterRollback = try await db.receipts("B")
    precondition(afterRollback.count == 1)
    try await restart.endJob("A")
    let pending = try await db.resume("A")
    precondition(pending == nil)
    print("receipt isolation, permission pruning and resume passed")
  }
}
