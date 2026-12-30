import BackgroundTasks
import CryptoKit
import Foundation
import Network
import Photos
import SwiftUI

final class AlbumClient: NSObject, URLSessionTaskDelegate {
  lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
  func close() { session.invalidateAndCancel() }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
  func call(_ op: String, _ body: [String: Any] = [:]) async throws -> Any {
    // A restarted PacketTunnel can take a few seconds to regain its route.
    // Never retry an enqueue, device selection or a change of trust.
    guard ["open", "identity", "photo-check", "photo-status"].contains(op) else {
      return try await request(op, body)
    }
    do { return try await request(op, body) } catch {
      try Task.checkCancellation()
      if case AlbumError.changed = error { throw error }
      try await Task.sleep(nanoseconds: 1_500_000_000)
      return try await request(op, body)
    }
  }
  private func request(_ op: String, _ body: [String: Any]) async throws -> Any {
    guard let url = URL(string: LocalApiClient.baseURL + "/api/v1/xfer/" + op) else {
      throw AlbumError.disconnected
    }
    var request = URLRequest(url: url, timeoutInterval: 60)
    if op != "open" {
      request.httpMethod = "POST"
      request.setValue("1", forHTTPHeaderField: "X-MyNet-Xfer")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let (data, response) = try await session.data(for: request)
    let code = (response as? HTTPURLResponse)?.statusCode
    if op == "open", code == 303 { return true }
    if code == 401 || code == 403 { throw AlbumError.changed }
    guard code == 200, let env = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let result = env["data"]
    else { throw AlbumError.disconnected }
    return result
  }
  func destination() async throws -> Destination {
    _ = try await call("open")
    guard let identity = try await call("identity") as? [String: Any],
      let id = identity["storage_id"] as? String, id.count == 64, id.allSatisfy({ $0.isHexDigit })
    else { throw AlbumError.disconnected }
    let root = AppGroupPaths.homeURL.appendingPathComponent("var/xfer/" + id)
    let raw = try Data(contentsOf: root.appendingPathComponent("last-photo-target.json"))
    let target = try JSONDecoder().decode([String: String].self, from: raw)
    guard let node = target["node"], let cert = target["cert"], cert.count == 64 else {
      throw AlbumError.unavailable
    }
    return Destination(root: root, node: node, cert: cert)
  }
  func send(_ dest: Destination, ids: [String], policy: AlbumPolicy, monitor: NWPathMonitor)
    async throws
  {
    try Task.checkCancellation()
    guard policy.active(), policy.allows(monitor.currentPath) else { throw AlbumError.network }
    guard
      let id = try await call("photo-repair", ["node": dest.node, "cert": dest.cert, "files": ids])
        as? String
    else { throw AlbumError.disconnected }
    do {
      var attempt = 0
      while true {
        try Task.checkCancellation()
        guard policy.active(), policy.allows(monitor.currentPath) else { throw AlbumError.network }
        guard let status = try await call("photo-status", ["id": id]) as? [String: Any] else {
          throw AlbumError.disconnected
        }
        switch status["state"] as? String {
        case "completed":
          guard
            (status["committed_assets"] as? Int ?? 0)
              + (status["skipped_already_committed"] as? Int ?? 0) == ids.count
          else { throw AlbumError.unavailable }
          return
        case "failed", "cancelled", "paused": throw AlbumError.disconnected
        default:
          try await Task.sleep(nanoseconds: AlbumBatch.pollDelay(attempt))
          attempt = min(3, attempt + 1)
        }
      }
    } catch {
      let cleanup = Task { try? await self.call("photo-cancel", ["id": id]) }
      _ = await cleanup.value
      throw error
    }
  }
}

extension AlbumClient {
  func check(_ dest: Destination, _ hashes: [String]) async throws -> (Int64, [Bool]) {
    guard try await destination().pin == dest.pin else { throw AlbumError.changed }
    guard
      let reply = try await call(
        "photo-check", ["node": dest.node, "cert": dest.cert, "files": hashes]) as? [String: Any],
      let free = reply["available"] as? Int64, let flags = reply["present"] as? [Bool],
      flags.count == hashes.count
    else { throw AlbumError.disconnected }
    return (free, flags)
  }
}

actor AlbumTransfer {
  static let shared = AlbumTransfer()
  func inspect(_ item: AlbumItem, policy: AlbumPolicy, monitor: NWPathMonitor) async throws
    -> [AlbumResource]
  {
    var manifest = [AlbumResource]()
    for resource in try item.resources(policy) {
      manifest.append(
        try await AlbumReader().read(resource, file: nil, policy: policy, monitor: monitor))
    }
    return manifest
  }
  // Staging stays off the main actor. PhotoKit streams into private files;
  // only metadata is retained while assembling the batch.
  func stage(
    _ item: AlbumItem, _ policy: AlbumPolicy, _ dest: Destination, _ monitor: NWPathMonitor
  ) async throws -> (AlbumReceipt, [AlbumUpload]) {
    let resources = try item.resources(policy)
    var manifest = [AlbumResource]()
    var uploads = [AlbumUpload]()
    var dirs = [URL]()
    var finished = false
    defer {
      if !finished { for dir in dirs { try? FileManager.default.removeItem(at: dir) } }
    }
    for resource in resources {
      try Task.checkCancellation()
      guard policy.active(), policy.allows(monitor.currentPath) else { throw AlbumError.network }
      guard item.asset() != nil else { throw AlbumError.permission }
      let id = albumDigest(UUID().uuidString)
      let dir = dest.root.appendingPathComponent("out/" + id)
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      dirs.append(dir)
      let name = (resource.originalFilename as NSString).lastPathComponent
      guard !name.isEmpty, name != ".", name != ".." else { throw AlbumError.unavailable }
      let entry = try await AlbumReader().read(
        resource, file: dir.appendingPathComponent(name), policy: policy, monitor: monitor)
      manifest.append(entry)
      uploads.append(AlbumUpload(id: id, digest: entry.digest, size: entry.size))
    }
    var seen = Set<String>()
    let distinct = uploads.filter { seen.insert($0.digest).inserted }
    finished = true
    return (AlbumReceipt(hashes: distinct.map(\.digest), bytes: distinct.reduce(0) { $0 + $1.size },
                         time: Date(), resources: manifest), uploads)
  }
}

@MainActor
final class AlbumBackup: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
  static let shared = AlbumBackup()
  static let taskID = "club.mynet.gnb.album"
  let store = AlbumStore.shared
  let monitor = NWPathMonitor()
  @Published var wifiReady = false
  @Published var message = "手动选择 · 自动备份未开启"
  @Published var dest: Destination?
  @Published var free: Int64?
  @Published var items = [AlbumItem]()
  @Published var receipts = [String: AlbumReceipt]()
  @Published var verified = Set<String>()
  @Published var throughput = ""
  func known(_ item: AlbumItem) -> Bool {
    verified.contains(item.stamp)
      || (!policy.pairs && item.live && verified.contains(item.stamp + ".still"))
  }
  var completedCount: Int { items.lazy.filter { self.known($0) }.count }
  var missingCount: Int {
    items.lazy.filter { !self.known($0) && self.missing.contains($0.stamp) }.count
  }

  @Published var history = [String]()
  @Published var job: AlbumJob?
  @Published var running = false
  @Published var scanning = false
  @Published var enabled = false
  @Published var auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
  @Published var albums = [String: String]()
  @Published var policy = AlbumPolicy()
  var work: Task<Bool, Never>?
  var manualPause = false
  func pause() {
    manualPause = true
    work?.cancel()
  }
  var indexTask: Task<Void, Never>?
  var observing = false
  @Published var opened = false
  var access: Bool { auth == .limited || auth == .authorized }
  var pin: String { dest?.pin ?? "" }
  var autoKey = "album.auto.v2"
  @Published var activeCollection: String?
  @Published var lastCheck: Date?
  @Published var targetName = ""
  @Published var management = ""
  @Published var missing = Set<String>()
  @Published var checking = false
  func identify(_ d: Destination) async {
    let identity = await LocalApiClient.getIdentity().data
    guard let user = identity?["user_id"], let tenant = identity?["tenant_id"],
      let rows = await LocalApiClient.getCloudNodes().data?["nodes"] as? [[String: Any]],
      !Task.isCancelled, pin == d.pin
    else { return }
    for row in rows {
      guard let id = row["node_id"], String(describing: id) == d.node,
        let owner = row["user_id"], String(describing: owner) == String(describing: user)
      else { continue }
      if let t = row["tenant_id"], String(describing: t) != String(describing: tenant) { continue }
      targetName = row["node_name"] as? String ?? ""
      management = row["device_status"] as? String ?? ""
    }
  }
  func forgetView() {
    opened = false
    indexTask?.cancel()
    if observing {
      PHPhotoLibrary.shared().unregisterChangeObserver(self)
      observing = false
    }
    items = []
    albums = [:]
    activeCollection = nil
  }
  func register() {
    monitor.pathUpdateHandler = { [weak self] path in
      let allowed = AlbumPolicy().allows(path)
      Task { @MainActor in
        guard let self = self else { return }
        self.wifiReady = allowed
        if !allowed && self.running {
          self.work?.cancel()
          self.message = "等待非计费 Wi-Fi，已保存进度"
        }
      }
    }
    monitor.start(queue: DispatchQueue(label: "club.mynet.album.network"))
    UIDevice.current.isBatteryMonitoringEnabled = true
    enabled = UserDefaults.standard.string(forKey: autoKey) != nil
    if !enabled && UserDefaults.standard.string(forKey: "mynet.backup.pin") != nil {
      message = "旧自动备份已暂停，请重新确认范围"
    }
    BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskID, using: .main) { task in
      Task { @MainActor in
        let service = AlbumBackup.shared
        let token = UUID()
        task.expirationHandler = {
          Task { @MainActor in
            if service.backgroundToken == token { service.work?.cancel() }
          }
        }
        let ok = await service.run(background: token)
        task.expirationHandler = nil
        task.setTaskCompleted(success: ok)
        service.schedule()
      }
    }
    schedule()
  }
  func schedule() {
    guard enabled || todayApproval != nil else { return }
    if let approval = todayApproval, Date() >= approval.end {
      disarmToday()
      return
    }
    let req = BGProcessingTaskRequest(identifier: Self.taskID)
    req.requiresNetworkConnectivity = true
    req.requiresExternalPower = todayApproval == nil && policy.power
    req.earliestBeginDate = Date(timeIntervalSinceNow: 900)
    do { try BGTaskScheduler.shared.submit(req) } catch { message = "系统未安排后台任务，请检查后台刷新" }
  }
  nonisolated func photoLibraryDidChange(_ change: PHChange) {
    Task { @MainActor in self.reload() }
  }
  func reload() {
    auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    indexTask?.cancel()
    if auth == .limited {
      items = []
      albums = [:]
    }
    if !access {
      disarmToday()
      work?.cancel()
      items = []
      albums = [:]
      receipts = [:]
      verified = []
      job = nil
      if auth == .denied || auth == .restricted {
        disable()
        Task { try? await store.clear() }
      }
    }
    indexTask = Task { await load() }
  }
  func load() async {
    let client = AlbumClient()
    defer { client.close() }
    async let target = client.destination()
    checking = true
    defer {
      if !Task.isCancelled {
        checking = false
        scanning = false
      }
    }
    if opened && access {
      verified = []
      missing = []
      if !observing {
        PHPhotoLibrary.shared().register(self)
        observing = true
      }
      scanning = true

      var names = [String: String]()
      PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        .enumerateObjects { a, _, _ in names[a.localIdentifier] = a.localizedTitle ?? "相簿" }
      albums = names
      do {
        items = try await store.scan(activeCollection) { batch in
          if !Task.isCancelled { self.items = batch }
        }
      } catch {
        if !Task.isCancelled {
          items = []
          message = "所选相簿不可用"
        }
        return
      }
    }
    if !Task.isCancelled { scanning = false }
    let next = try? await target
    if Task.isCancelled { return }
    if next?.pin != dest?.pin {
      if !running {
        receipts = [:]
        job = nil
        policy = AlbumPolicy()
      }
      free = nil
      verified = []
      history = []
      lastCheck = nil
      missing = []
      targetName = ""
      management = ""
    }
    dest = next
    guard let d = next else {
      message = "请连接组网，并在文件快传中确认接收设备"
      return
    }
    let key = d.pin
    await identify(d)
    guard !Task.isCancelled, pin == key else { return }
    if enabled && UserDefaults.standard.string(forKey: autoKey) != key {
      disable()
      message = "设备或账号变化，请重新确认"
    }
    if !running && access {
      history = (try? await store.read(key + "history", [String].self)) ?? []
      job = try? await store.resume(key)
      if enabled, let saved = try? await store.read(key + "policy", AlbumPolicy.self) {
        policy = saved
      }
    }
    guard !Task.isCancelled, key == pin else { return }
    if running { return }
    let capacity = policy.allows(monitor.currentPath) ? try? await client.check(d, []).0 : nil
    guard !Task.isCancelled, key == pin else { return }
    free = capacity
    if !opened || !access || running {
      if !running && free == nil { message = "接收端未响应，请确认设备在线并已配对" }
      return
    }
    lastCheck = try? await store.read(key + "last", Date.self)
    let visible = Set(items.map(\.stamp))
    if activeCollection == nil {
      do { try await store.synchronize(key, items) } catch {
        if !Task.isCancelled { message = "本机索引不可用，请检查存储空间" }
        return
      }
    }
    let cached = (try? await store.receipts(key, visible: visible)) ?? [:]
    guard !Task.isCancelled, key == pin, !running else { return }
    receipts = cached
    verified = []
    missing = []
    scanning = false
    let candidates = receipts.filter {
      visible.contains(String($0.key.prefix(64))) && !$0.value.hashes.isEmpty
    }
    var page = [String: AlbumReceipt]()
    func verify() async throws {
      let hashes = Array(Set(page.values.flatMap(\.hashes)))
      guard policy.allows(monitor.currentPath) else { throw AlbumError.network }
      let (_, states) = try await client.check(d, hashes)
      try Task.checkCancellation()
      guard key == pin, !running else { throw AlbumError.changed }
      let present = Set(zip(hashes, states).compactMap { $0.1 ? $0.0 : nil })
      for (stamp, r) in page {
        if present.isSuperset(of: r.hashes) {
          verified.insert(stamp)
        } else {
          missing.insert(String(stamp.prefix(64)))
        }
      }
      page.removeAll()
    }
    if free != nil {
      do {
        for (stamp, r) in candidates {
          if page.values.reduce(0, { $0 + $1.hashes.count }) + r.hashes.count > 32 {
            try await verify()
          }
          page[stamp] = r
        }
        if !page.isEmpty { try await verify() }
        lastCheck = Date()
        try await store.put(key + "last", lastCheck)
      } catch { if !Task.isCancelled && !running { free = nil } }
    }
    if !running && !Task.isCancelled {
      message = free == nil ? "接收端待核对，请检查连接或更新接收端" : "已核对 \(completedCount) 项 · 可见 \(items.count) 项"
    }
  }
  func disable() {
    message = "自动备份已关闭"
    enabled = false
    UserDefaults.standard.removeObject(forKey: autoKey)
    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID)
    work?.cancel()
  }
  func enable(_ q: AlbumQuery) async {
    guard policy.allows(monitor.currentPath), let d = dest, access, free != nil, !scanning, !running
    else { return }
    var p = policy
    p.pin = d.pin
    p.approval = UUID().uuidString
    p.filter = q
    p.filter.collection = activeCollection
    p.limited = auth == .limited ? Set(items.map(\.id)) : nil
    do { try await store.put(d.pin + "policy", p) } catch {
      message = "无法保存策略"
      return
    }
    UserDefaults.standard.set(d.pin, forKey: autoKey)
    enabled = true
    policy = p
    message = "已开启 · 等待系统调度"
    schedule()
  }
  private let todayKey = "album.once.today.v1"
  private var todayApproval: (pin: String, approval: String, end: Date)? {
    guard let saved = UserDefaults.standard.dictionary(forKey: todayKey),
      let pin = saved["pin"] as? String, let approval = saved["approval"] as? String,
      let end = saved["end"] as? Date
    else { return nil }
    return (pin, approval, end)
  }
  private var todayRetry: Task<Void, Never>?
  private func retryTodayWhenConnected() {
    guard let approval = todayApproval, !running, !manualPause else { return }
    todayRetry?.cancel()
    todayRetry = Task { @MainActor in
      do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
      guard let current = todayApproval, current.approval == approval.approval,
        !running, !manualPause, UIApplication.shared.applicationState == .active
      else { return }
      todayRetry = nil
      if Date() >= current.end {
        disarmToday()
        message = "今日备份已到期"
        return
      }
      guard policy.allows(monitor.currentPath) else {
        retryTodayWhenConnected()
        return
      }
      _ = await run()
    }
  }
  private func disarmToday() {
    todayRetry?.cancel()
    todayRetry = nil
    UserDefaults.standard.removeObject(forKey: todayKey)
    if !enabled { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID) }
  }
  func backupToday(_ photos: [AlbumItem], target: String, end: Date) async {
    guard let d = dest, d.pin == target, access, !running, !enabled, job == nil,
      end > Date(), end == AlbumPolicy.todayEnd(), !photos.isEmpty,
      photos.allSatisfy({ !$0.video }), policy.allows(monitor.currentPath)
    else {
      message = "请重新确认 Wi-Fi、照片权限和接收设备"
      return
    }
    forgetView()
    checking = false
    scanning = false
    var p = AlbumPolicy()
    p.stopAt = end
    p.pin = target
    p.filter.media = .photos
    p.limited = auth == .limited ? Set(photos.map(\.id)) : nil
    let batch = AlbumJob(
      automatic: true, policy: p, items: Array(photos.reversed()), total: photos.count)
    _ = await launch {
      guard try await self.store.resume(target) == nil, self.pin == target else {
        throw AlbumError.changed
      }
      try Task.checkCancellation()
      try await self.store.put(target + "job", batch)
      self.job = batch
      UserDefaults.standard.set(
        ["pin": target, "approval": p.approval, "end": end] as [String: Any], forKey: self.todayKey)
      self.schedule()
      return try await self.process(batch, d)
    }
  }
  private func resumeToday(
    _ approval: (pin: String, approval: String, end: Date), background: UUID?
  ) async -> Bool {
    guard !running else { return false }
    guard Date() < approval.end, access else {
      disarmToday()
      message = "本次授权已结束，已保留完成记录"
      return false
    }
    backgroundToken = background
    defer { backgroundToken = nil }
    return await launch {
      let client = AlbumClient()
      defer { client.close() }
      let d = try await client.destination()
      guard d.pin == approval.pin, let batch = try await self.store.resume(d.pin),
        batch.automatic, batch.policy.pin == d.pin, batch.policy.approval == approval.approval,
        batch.policy.stopAt == approval.end, !batch.items.isEmpty
      else {
        self.disarmToday()
        throw AlbumError.changed
      }
      self.dest = d
      self.receipts = try await self.store.receipts(d.pin)
      self.history = try await self.store.read(d.pin + "history", [String].self) ?? []
      return try await self.process(batch, d)
    }
  }
  private var backgroundToken: UUID?
  func run(background: UUID? = nil) async -> Bool {
    if auth != PHPhotoLibrary.authorizationStatus(for: .readWrite) {
      reload()
      return false
    }
    if let approval = todayApproval { return await resumeToday(approval, background: background) }
    if opened && !running && background == nil {
      reload()
      return false
    }
    guard enabled, !running, let key = UserDefaults.standard.string(forKey: autoKey) else {
      return false
    }
    backgroundToken = background
    defer { backgroundToken = nil }
    if background != nil {
      indexTask?.cancel()
      checking = false
      scanning = false
    }
    return await launch {
      let client = AlbumClient()
      defer { client.close() }
      let d = try await client.destination()
      guard d.pin == key, let p = try await self.store.read(key + "policy", AlbumPolicy.self),
        p.pin == key
      else {
        self.disable()
        throw AlbumError.changed
      }
      let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
      guard auth == .authorized || (auth == .limited && p.limited != nil) else {
        self.disable()
        throw AlbumError.permission
      }
      guard p.allows(self.monitor.currentPath),
        !p.power || [.charging, .full].contains(UIDevice.current.batteryState)
      else { throw AlbumError.network }
      try Task.checkCancellation()
      guard self.enabled, UserDefaults.standard.string(forKey: self.autoKey) == key else {
        return false
      }
      self.policy = p
      self.dest = d
      self.receipts = try await self.store.receipts(key)
      self.history = try await self.store.read(key + "history", [String].self) ?? []
      if let pending = try await self.store.resume(key) {
        if pending.automatic && pending.policy.pin == key && pending.policy.approval == p.approval
          && !pending.items.isEmpty
        {
          return try await self.process(pending, d)
        }
        self.job = pending
        self.message = "有未完成任务，请先继续或取消"
        return false
      }
      let list = try await self.store.scan(p.filter.collection) { _ in }
      let selected = list.filter {
        p.limited?.contains($0.id) != false && $0.matches(p.filter, known: false)
      }
      if selected.isEmpty { return true }
      return try await self.process(
        AlbumJob(automatic: true, policy: p, items: selected, total: selected.count), d)
    }
  }
  func start(_ list: [AlbumItem], resume: Bool = false, filter: AlbumQuery = AlbumQuery()) async {
    guard let d = dest, !running, access, resume || job == nil else { return }
    indexTask?.cancel()
    checking = false
    scanning = false
    var p = policy
    p.pin = d.pin
    p.filter = filter
    p.filter.collection = activeCollection
    let next = resume ? job : AlbumJob(policy: p, items: list, total: list.count)
    guard var batch = next, batch.policy.pin == d.pin else { return }
    if resume {
      guard batch.policy.active() else {
        message = "本次授权已过期，请取消剩余任务后重新选择"
        return
      }
      if let end = batch.policy.stopAt {
        UserDefaults.standard.set(
          ["pin": d.pin, "approval": batch.policy.approval, "end": end] as [String: Any],
          forKey: todayKey)
        batch.automatic = true
        schedule()
      } else {
        batch.automatic = false
      }
      batch.retries += 1
    }
    if batch.items.isEmpty {
      batch.items = batch.failed
      batch.failed = []
    }
    _ = await launch { try await self.process(batch, d) }
  }
  func launch(_ action: @escaping @MainActor () async throws -> Bool) async -> Bool {
    guard !running else { return false }
    todayRetry?.cancel()
    todayRetry = nil
    manualPause = false
    running = true
    let t = Task { @MainActor in
      do { return try await action() } catch AlbumError.network {
        message = "等待非计费 Wi-Fi 或充电"
      } catch AlbumError.space {
        disarmToday()
        message = "空间不足，请释放空间后继续"
      } catch AlbumError.permission {
        disarmToday()
        message = "访问范围或照片版本改变，请重新选择"
      } catch AlbumError.changed {
        disarmToday()
        message = "设备或账号改变，已暂停"
      } catch {
        message = Task.isCancelled ? "已暂停，可从当前项目继续" : "等待接收设备上线，请确认连接及配对"
      }
      return false
    }
    work = t
    // A foreground transfer may finish its current work during the short
    // background grace period. BGProcessingTask has its own expiration handler.
    var lease = UIBackgroundTaskIdentifier.invalid
    if backgroundToken == nil {
      lease = UIApplication.shared.beginBackgroundTask(withName: "AlbumBackup") {
        t.cancel()
        if lease != .invalid {
          UIApplication.shared.endBackgroundTask(lease)
          lease = .invalid
        }
      }
    }
    defer { if lease != .invalid { UIApplication.shared.endBackgroundTask(lease) } }
    let ok = await t.value
    if t.isCancelled && manualPause, var pending = job, pending.automatic {
      if pending.policy.stopAt != nil { disarmToday() }
      pending.automatic = false
      pending.task = UUID().uuidString
      try? await store.put(pending.policy.pin + "job", pending)
      job = pending
    }
    running = false
    work = nil
    if !ok && todayApproval != nil && !manualPause {
      retryTodayWhenConnected()
    }
    return ok
  }
  func process(_ batch: AlbumJob, _ d: Destination) async throws -> Bool {
    var b = batch
    var timer: Task<Void, Never>?
    if let end = b.policy.stopAt {
      let current = work
      timer = Task { @MainActor in
        while !Task.isCancelled && Date() < end {
          do {
            try await Task.sleep(
              nanoseconds: UInt64(min(30, max(0.01, end.timeIntervalSinceNow)) * 1e9))
          } catch { return }
        }
        if !Task.isCancelled { current?.cancel() }
      }
    }
    defer { timer?.cancel() }
    b.task = UUID().uuidString
    let key = d.pin
    let started = Date()
    let initialBytes = batch.bytes
    throughput = ""
    defer { throughput = "" }
    let client = AlbumClient()
    defer { client.close() }
    try Task.checkCancellation()
    job = b
    try await store.put(key + "job", b)
    var timings = AlbumTimings()
    func validate(_ item: AlbumItem) throws {
      if b.automatic && PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited
        && b.policy.limited?.contains(item.id) != true
      {
        throw AlbumError.permission
      }
      if b.policy.stopAt != nil {
        guard b.policy.active(), let approval = todayApproval,
          approval.approval == b.policy.approval, approval.pin == key,
          approval.end == b.policy.stopAt, !item.video
        else {
          disarmToday()
          throw AlbumError.changed
        }
      } else if b.automatic && (!enabled || UserDefaults.standard.string(forKey: autoKey) != key) {
        throw AlbumError.changed
      }
      let path = monitor.currentPath
      guard b.policy.allows(path)
      else { throw AlbumError.network }
      try Task.checkCancellation()
      let currentAuth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
      guard currentAuth == .authorized || currentAuth == .limited else {
        throw AlbumError.permission
      }
      if b.policy.power && ![.charging, .full].contains(UIDevice.current.batteryState) {
        throw AlbumError.network
      }
      guard item.asset() != nil else { throw AlbumError.permission }
    }
    func stamp(_ item: AlbumItem) -> String {
      item.stamp + (item.live && !b.policy.pairs ? ".still" : "")
    }
    var unknownSizes = 0
    var remainingBytes: Int64 = 0
    for item in b.items {
      if let bytes = receipts[stamp(item)]?.bytes { remainingBytes += bytes }
      else { unknownSizes += 1 }
    }
    while !b.items.isEmpty {
      let done = b.total - b.items.count - b.failed.count
      message = "核对与备份 \(done)/\(b.total) · \(albumBytes(b.bytes))"
      var candidates = [AlbumItem]()
      var hashes = Set<String>()
      for item in b.items.suffix(AlbumBatch.maxItems).reversed() {
        if item.video && !candidates.isEmpty { break }
        try validate(item)
        let cached = receipts[stamp(item)]?.hashes ?? []
        if hashes.union(cached).count > AlbumBatch.maxDigests {
          if candidates.isEmpty { candidates.append(item) }
          break
        }
        hashes.formUnion(cached)
        candidates.append(item)
        if item.video { break }
      }
      guard !candidates.isEmpty else { throw AlbumError.unavailable }
      var confirmed = Set<String>()
      if !hashes.isEmpty {
        let before = ProcessInfo.processInfo.systemUptime
        let list = Array(hashes)
        let (_, states) = try await client.check(d, list)
        timings.check += ProcessInfo.processInfo.systemUptime - before
        confirmed = Set(zip(list, states).compactMap { $0.1 ? $0.0 : nil })
      }
      var staged = [AlbumUpload]()
      var prepared = [String: AlbumReceipt]()
      var failed = Set<String>()
      var pending = Set<String>()
      var page = [AlbumItem]()
      var stagedBytes: Int64 = 0
      defer {
        // An interrupted native session may still be reading its source files.
        for file in staged where !pending.contains(file.id) {
          try? FileManager.default.removeItem(at: d.root.appendingPathComponent("out/" + file.id))
        }
      }
      let preparing = ProcessInfo.processInfo.systemUptime
      for item in candidates {
        try validate(item)
        page.append(item)
        let key = stamp(item)
        if let r = receipts[key], !r.hashes.isEmpty, confirmed.isSuperset(of: r.hashes) { continue }
        do {
          let (receipt, uploads) = try await AlbumTransfer.shared.stage(item, b.policy, d, monitor)
          prepared[key] = receipt
          staged += uploads
          stagedBytes += uploads.reduce(0) { $0 + $1.size }
        } catch AlbumError.unavailable { failed.insert(key) }
          catch let error as NSError where error.domain == PHPhotosErrorDomain { failed.insert(key) }
        if stagedBytes >= AlbumBatch.softBytes || staged.count >= AlbumBatch.maxDigests { break }
      }
      timings.preparation += ProcessInfo.processInfo.systemUptime - preparing
      func validatePage() throws {
        for item in page where !failed.contains(stamp(item)) { try validate(item) }
      }
      try await AlbumBatch.upload(
        staged, reserve: b.policy.stopAt == nil ? 0 : 5_368_709_120, timings: &timings,
        check: { list in
          try validatePage()
          return try await client.check(d, list)
        },
        send: { ids in
          try validatePage()
          pending.formUnion(ids)
          try await client.send(d, ids: ids, policy: b.policy, monitor: monitor)
          pending.subtract(ids)
        })
      try validatePage()
      // Only checkpoint an entire, verified prefix of the remaining stack.
      for item in page {
        let id = stamp(item)
        if let bytes = receipts[id]?.bytes { remainingBytes -= bytes }
        else { unknownSizes -= 1 }
        if failed.contains(id) {
          b.failed.append(item)
        } else {
          if var receipt = prepared[id] {
            receipt.time = Date()
            try await store.receipt(key, id, receipt)
            receipts[id] = receipt
            b.bytes += receipt.bytes
          }
          verified.insert(id)
        }
        missing.remove(item.stamp)
        b.items.removeLast()
      }
      let elapsed = Date().timeIntervalSince(started)
      if elapsed > 0 && b.bytes > initialBytes {
        let rate = Double(b.bytes - initialBytes) / elapsed
        throughput = "平均处理 " + albumBytes(Int64(rate)) + "/秒"
        if unknownSizes == 0 && remainingBytes > 0 && rate > 0 {
          throughput += " · 预计剩余 " + String(Int(Double(remainingBytes) / rate)) + " 秒"
        }
        if timings.send > 0 {
          throughput += " · 上传阶段 " + albumBytes(Int64(Double(timings.submittedBytes) / timings.send)) + "/秒"
        }
      }
      job = b
      try Task.checkCancellation()
      try await store.checkpoint(key, b)
    }
    message =
      "已核对 \(b.total-b.failed.count)/\(b.total) · \(albumBytes(b.bytes))"
      + (b.failed.isEmpty ? "" : " · \(b.failed.count) 项原件不可用或核对失败")
    let summary =
      b.policy.filter.summary + " · " + message + " · " + timings.summary
      + (b.retries > 0 ? " · 重试 " + String(b.retries) + " 次" : "")
    history = Array(([Date().formatted() + " " + summary] + history).prefix(50))
    try await store.put(key + "history", history)
    if b.policy.stopAt != nil { disarmToday() }
    if b.failed.isEmpty {
      try await store.endJob(key)
      job = nil
    }
    return b.failed.isEmpty
  }
  func cancel() async {
    let key = pin
    if job?.policy.stopAt != nil { disarmToday() }
    work?.cancel()
    _ = await work?.value
    do { try await store.endJob(key) } catch {
      message = "取消记录未能保存"
      return
    }
    job = nil
    message = "已取消，保留已提交文件"
  }
}
func albumBytes(_ n: Int64) -> String {
  ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}
