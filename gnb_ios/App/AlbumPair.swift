import SwiftUI

struct AlbumPair: View {
  @Environment(\.dismiss) var dismiss
  @ObservedObject var service = AlbumBackup.shared
  @State var request = ""
  @State var expiry = Date.distantPast
  @State var scanning = false
  @State var recipient = ""
  @State var cert = ""
  @State var shortCode = ""
  @State var message = ""
  @State var busy = false
  @State var peers = [String: String]()

  func prepare() async {
    busy = true
    defer { busy = false }
    recipient = ""
    let client = AlbumClient()
    defer { client.close() }
    do {
      _ = try await client.call("open")
      guard let identity = try await client.call("identity") as? [String: Any],
        let id = identity["node_id"] as? String, let cert = identity["cert_sha256"] as? String,
        let me = await LocalApiClient.getIdentity().data, let user = me["user_id"],
        let tenant = me["tenant_id"],
        let rows = await LocalApiClient.getCloudNodes().data?["nodes"] as? [[String: Any]]
      else { throw AlbumError.disconnected }
      var names = [String: String]()
      for row in rows {
        guard let node = row["node_id"], let owner = row["user_id"],
          String(describing: owner) == String(describing: user)
        else { continue }
        if let t = row["tenant_id"], String(describing: t) != String(describing: tenant) {
          continue
        }
        let key = String(describing: node)
        if key != id { names[key] = row["node_name"] as? String ?? "我的设备" }
      }
      peers = names
      if names.count == 1, let only = names.keys.first { recipient = only }
      request = id + "/" + cert + "/" + albumDigest(UUID().uuidString)
      expiry = Date().addingTimeInterval(180)
      message = names.isEmpty ? "同账号下未发现其他设备" : ""
    } catch { message = "请先登录并连接组网" }
  }
  func scan(_ value: String) {
    scanning = false
    let fields = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard Date() < expiry, fields.count == 7, fields[0] == "mynet-album-v1",
      fields[1...3].joined(separator: "/") == request, fields[4] == recipient,
      fields[5].count == 64, fields[5].allSatisfy({ $0.isHexDigit }), fields[6].count == 64
    else {
      message = "请求过期或设备不匹配，请重新核对"
      return
    }
    cert = fields[5]
    shortCode = String(albumDigest(value).prefix(8))
    message = ""
  }
  func finish() async {
    guard Date() < expiry, !shortCode.isEmpty else {
      message = "请求已过期，请重新配对"
      return
    }
    busy = true
    defer { busy = false }
    let client = AlbumClient()
    defer { client.close() }
    let selected = recipient
    do {
      _ = try await client.call("open")
      _ = try await client.call("identity")
      _ = try await client.call("photo-select", ["node": selected, "cert": cert])
      service.disable()
      service.reload()
      dismiss()
    } catch { message = "连接失败，请检查 Mac 是否已允许、组网是否可用及证书是否变更。" }
  }
  var body: some View {
    List {
      Section("选择同账号接收设备") {
        ForEach(peers.keys.sorted(), id: \.self) { key in
          Button {
            recipient = key
            shortCode = ""
            cert = ""
          } label: {
            HStack {
              Text(peers[key] ?? "我的设备")
              Spacer()
              if key == recipient { Image(systemName: "checkmark") }
            }
          }.disabled(busy || !shortCode.isEmpty)
        }
        Text("设备列表来自账号。完成配对时将验证相册接收能力。").font(.caption)
      }
      if !recipient.isEmpty {
        Section("在自己的 Mac 上确认") {
          Text("复制请求，在 Mac 文件快传的对端配对信息中粘贴，点击「生成 iPhone 配对二维码」。请在 3 分钟内完成。")
          Button("复制配对请求") {
            UIPasteboard.general.setItems(
              [["public.utf8-plain-text": request]], options: [.expirationDate: expiry])
            message = "已复制，仅用于本次配对"
          }
          if shortCode.isEmpty {
            Button("扫描 Mac 二维码") { scanning = true }
          } else {
            Text("在 Mac 输入以下核对码并确认允许接收")
            Text(shortCode).font(.title.monospaced())
            Button("确认连接到 " + (peers[recipient] ?? "我的设备")) { Task { await finish() } }.disabled(
              busy)
            Text("切换设备后需重新确认自动备份。").font(.caption)
          }
        }
      }
      if !request.isEmpty {
        Button("重新生成配对请求") {
          shortCode = ""
          cert = ""
          request = ""
          Task { await prepare() }
        }.disabled(busy)
      }
      if busy { ProgressView() }
      if !message.isEmpty { Text(message) }
    }
    .navigationTitle("配对接收设备")
    .task { await prepare() }
    .fullScreenCover(isPresented: $scanning) {
      QRScannerView(onFound: scan, onCancel: { scanning = false })
    }
  }
}
