// Two real xfer engines on loopback. No cloud, Photos, tunnel or user data.
import CryptoKit
import Foundation

@_silgen_name("mynet_xfer_new") func makeEngine() -> OpaquePointer
@_silgen_name("mynet_xfer_close") func closeEngine(_ h: OpaquePointer)
@_silgen_name("mynet_xfer_call") func callEngine(_ h: OpaquePointer, _ input: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
@_silgen_name("mynet_xfer_free") func freeReply(_ p: UnsafeMutablePointer<CChar>)

typealias Map = [String: Any]
final class Engine {
  let handle = makeEngine()
  deinit { closeEngine(handle) }
  func call(_ request: Map) throws -> Any {
    let data = try JSONSerialization.data(withJSONObject: request)
    guard let output = String(decoding: data, as: UTF8.self).withCString({ callEngine(handle, $0) })
    else { throw AlbumError.disconnected }
    defer { freeReply(output) }
    return try JSONSerialization.jsonObject(with: Data(String(cString: output).utf8), options: .fragmentsAllowed)
  }
  func start(_ dir: URL) throws -> Map {
    try call(["op":"start","config":[
      "bind_vip":"127.0.0.1","bind_port":0,"data_dir":dir.path,
      "api_verifying_key_hex":"d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
      "max_parallel_streams":2,"rate_limit_bytes_per_sec":0
    ]]) as! Map
  }
}

@main struct Loopback {
  @MainActor static func bench(_ root: URL, count: Int, batch: Int, oldPoll: Bool) async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let mac = Engine(), phone = Engine()
    let receiver = try mac.start(root.appendingPathComponent("mac"))
    let sender = try phone.start(root.appendingPathComponent("phone"))
    let saved = root.appendingPathComponent("in")
    _ = try mac.call(["op":"register_backup_sender","sender":[
      "sender_node_id":"phone","sender_cert_sha256":sender["cert_sha256"]!,
      "device_slug":"phone","save_root":saved.path,"enabled":true,"reserved_disk_bytes":0
    ]])
    _ = try phone.call(["op":"update_backup_environment","snapshot":[
      "kind":"wifi","is_metered":false,"is_roaming":false,"is_charging":true,
      "battery_percent":100,"execution_mode":"foreground"
    ]])
    let target: Map = ["target_node_id":"mac","target_vip":"127.0.0.1",
      "target_port":receiver["listen_port"]!, "target_cert_sha256":receiver["cert_sha256"]!]
    var uploads = [AlbumUpload]()
    var assets = [String: Map]()
    for i in 0..<count {
      let bytes = Data(repeating: UInt8(i), count: 1024 * 1024)
      let digest = SHA256.hash(data: bytes).map { String(format:"%02x", $0) }.joined()
      let file = root.appendingPathComponent("sample-\(i)")
      try bytes.write(to: file)
      uploads.append(AlbumUpload(id: digest, digest: digest, size: Int64(bytes.count)))
      assets[digest] = ["asset_id":digest, "rel_path":digest + "/test.jpg", "abs_path":file.path]
    }
    var metrics = AlbumTimings()
    var checks = 0
    let start = ProcessInfo.processInfo.systemUptime
    for i in stride(from: 0, to: count, by: batch) {
      try await AlbumBatch.upload(Array(uploads[i..<min(i+batch,count)]), reserve: 0, timings: &metrics,
        check: { list in
          checks += 1
          let r = try phone.call(["op":"album_check", "target":target,"digests":list]) as! Map
          return (r["available"] as! Int64,r["present"] as! [Bool])
        }, send: { ids in
          let sid = try phone.call(["op":"start_photo_backup","target":target]) as! String
          _ = try phone.call(["op":"enqueue_assets","id":sid,"repair":true,"assets":ids.map { assets[$0]! }])
          for attempt in 0..<60 {
            let status = try phone.call(["op":"photo_backup_status","id":sid]) as! Map
            if status["state"] as? String == "completed" {
              precondition(status["committed_assets"] as? Int == ids.count)
              return
            }
            try await Task.sleep(nanoseconds: oldPoll ? 750_000_000 : AlbumBatch.pollDelay(attempt))
          }
          throw AlbumError.disconnected
        })
    }
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    for file in uploads {
      let data = try Data(contentsOf:saved.appendingPathComponent("phone/\(file.digest)/test.jpg"))
      let hash = SHA256.hash(data:data).map { String(format:"%02x", $0) }.joined()
      precondition(hash == file.digest)
    }
    precondition(metrics.submittedBytes == Int64(count * 1024 * 1024))
    print("batch=\(batch) fixedPoll=\(oldPoll) checks=\(checks) sessions=\(metrics.sessions) seconds=\(String(format:"%.3f", elapsed)) verified=\(count)")
    withExtendedLifetime(mac) {}
  }
  static func main() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try await bench(root.appendingPathComponent("old"), count: 8, batch: 1, oldPoll: true)
    try await bench(root.appendingPathComponent("poll"), count: 8, batch: 1, oldPoll: false)
    try await bench(root.appendingPathComponent("new"), count: 8, batch: AlbumBatch.maxItems, oldPoll: false)
  }
}
