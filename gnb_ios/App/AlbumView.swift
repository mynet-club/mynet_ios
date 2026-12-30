import PhotosUI
import SwiftUI

struct AlbumSettings: View {
  @ObservedObject var model: AppModel
  @ObservedObject var backup = AlbumBackup.shared
  @State var show = false
  var body: some View {
    SettingsMenuRow(title: "相册备份", subtitle: backup.message) { show = true }
      .sheet(isPresented: $show) {
        NavigationView {
          AlbumHome(model: model)
            .navigationTitle("相册备份")
            .toolbar { Button("完成") { show = false } }
        }.navigationViewStyle(.stack)
          .preferredColorScheme(
            UIScreen.main.traitCollection.userInterfaceStyle == .dark ? .dark : .light)
      }
  }
}

private struct AlbumTile: View {
  let item: AlbumItem
  var large = false
  @State var image: UIImage?
  @State var request: PHImageRequestID?
  static let manager = PHCachingImageManager()
  var body: some View {
    ZStack {
      Color.secondary.opacity(0.12)
      if let image = image {
        if large {
          Image(uiImage: image).resizable().scaledToFit()
        } else {
          GeometryReader { geo in
            Image(uiImage: image).resizable().scaledToFill().frame(
              width: geo.size.width, height: geo.size.height
            ).clipped()
          }
        }
      } else {
        Image(systemName: item.video ? "video" : "photo")
      }
    }.onAppear {
      guard let a = item.asset() else { return }
      let size: CGFloat = large ? 1400 : 300
      request = Self.manager.requestImage(
        for: a, targetSize: CGSize(width: size, height: size),
        contentMode: large ? .aspectFit : .aspectFill, options: nil
      ) { img, _ in image = img }
    }.onDisappear {
      if let id = request { Self.manager.cancelImageRequest(id) }
      image = nil
    }
  }
}
private struct TileFrames: PreferenceKey {
  static var defaultValue = [String: CGRect]()
  static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
    value.merge(nextValue()) { _, new in new }
  }
}

struct AlbumHome: View {
  @State private var todayConfirm = false
  @State private var todayPhotos = [AlbumItem]()
  @State private var todayEnd = Date.distantPast
  @State var slide = false
  @State var dragging: Bool?
  @State var frames = [String: CGRect]()
  @State var reviewLabel = ""
  @ObservedObject var model: AppModel
  @ObservedObject var b = AlbumBackup.shared
  @State var text = ""
  @State var filter = AlbumQuery()
  @State var previous = AlbumQuery()
  @State var excluded = Set<String>()
  @State var preview: AlbumItem?
  @State var batch = [AlbumItem]()
  @State var confirm = false
  @State var autoConfirm = false
  @State var target = ""
  @State var panel = false
  @State var details = false
  @State var showingGrid = false
  @State var limit = 120
  @State var mode = 0
  @State var scene: AlbumScene = .lake
  @State var sceneWork: Task<Void, Never>?
  @State var sceneIDs: Set<String>?
  @State var unsure = Set<String>()
  @State var sceneMessage = ""
  func stopScenes() {
    sceneWork?.cancel()
    sceneWork = nil
    sceneIDs = nil
    unsure = []
    sceneMessage = ""
  }
  func classify() {
    stopScenes()
    let snapshot = matches
    let key = b.pin
    let tag = scene
    sceneIDs = []
    sceneWork = Task {
      var hits = Set<String>()
      var low = Set<String>()
      var unavailable = 0
      for (n, item) in snapshot.enumerated() {
        let score = try? await AlbumScenes.shared.score(item, tag, pin: key)
        guard !Task.isCancelled, b.pin == key else { return }
        if let value = score {
          if value >= 0.65 {
            hits.insert(item.stamp)
          } else if value >= 0.12 {
            low.insert(item.stamp)
          }
        } else {
          unavailable += 1
        }
        sceneMessage = "本机识别 \(n+1)/\(snapshot.count) · 无法读取 \(unavailable)"
      }
      sceneIDs = hits
      unsure = low
      sceneWork = nil
    }
  }
  @State var undoSelection = Set<String>()
  var name: String {
    guard let id = b.dest?.node else { return "尚未选择设备" }
    let n = b.targetName.isEmpty ? model.displayNodeName(id) : b.targetName
    return n == id ? "上次配对的接收设备（尾号 " + String(id.suffix(4)) + "）" : n
  }
  var matches: [AlbumItem] {
    if filter.uncertain { return [] }
    return b.items.filter { item in
      let known = b.known(item)
      return sceneIDs?.contains(item.stamp) != false
        && (mode == 0 || (mode == 1 && known) || (mode == 2 && !known))
        && item.matches(filter, known: known)
    }
  }
  var scenes: some View {
    Section("画面内容 · 本机识别") {
      Picker("场景", selection: $scene) {
        ForEach(AlbumScene.allCases, id: \.self) { Text($0.rawValue) }
      }.onChange(of: scene) { _ in stopScenes() }
      if sceneWork == nil {
        Button("识别当前范围的本机缩略图") { classify() }.disabled(
          b.scanning || b.items.isEmpty || filter.uncertain)
      }
      if sceneIDs != nil {
        Text(sceneMessage)
        if !unsure.isEmpty {
          Button("仅复核低置信度 · \(unsure.count) 项") {
            sceneIDs = unsure
            unsure = []
          }
        }
        Button("停止并清除场景限制") { stopScenes() }
      }
    }
  }
  func previewPage(_ item: AlbumItem) -> some View {
    NavigationView {
      AlbumTile(item: item, large: true).navigationTitle(day(item)).toolbar {
        if let lat = item.lat, let lon = item.lon {
          Button("找附近照片") {
            previous = filter
            filter = AlbumQuery(nearby: .init(latitude: lat, longitude: lon))
            mode = 0
            stopScenes()
            details = true
            preview = nil
          }
        }
        Button("完成") { preview = nil }
      }
    }
  }
  enum Page: String, Identifiable {
    case destination = "接收设备"
    case choose = "选择照片"
    case search = "智能筛选"
    case history = "备份记录"
    case settings = "更多设置"
    var id: String { rawValue }
  }
  @State private var page: Page?
  @State private var cancelJob = false

  func row(_ destination: Page, _ image: String, _ tint: Color) -> some View {
    Button {
      if destination == .choose { showingGrid = true }
      page = destination
    } label: {
      HStack(spacing: 12) {
        Image(systemName: image).foregroundColor(.white).frame(width: 29, height: 29)
          .background(tint, in: RoundedRectangle(cornerRadius: 7))
        Text(destination.rawValue).foregroundColor(.primary)
        Spacer()
        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundColor(.secondary)
      }.padding(.vertical, 3).contentShape(Rectangle())
    }
    .accessibilityLabel(destination.rawValue)
  }

  var receiver: some View {
    Button {
      page = .destination
    } label: {
      HStack(spacing: 14) {
        Image(systemName: "laptopcomputer").font(.title2).foregroundColor(.blue)
          .frame(width: 48, height: 48).background(Color.blue.opacity(0.1), in: Circle())
        VStack(alignment: .leading, spacing: 5) {
          Text(b.dest == nil ? "选择接收设备" : name).font(.headline).foregroundColor(.primary)
          if model.running, let id = b.dest?.node, let peer = model.peers.first(where: { $0.id == id }) {
            Text("GNB " + peer.linkLabel + (peer.isLANNeighbor() ? " · 同局域网" : ""))
              .font(.caption).foregroundColor(.secondary)
          }
          if let free = b.free, b.wifiReady {
            Text("可用 " + albumBytes(free)).font(.subheadline).foregroundColor(.secondary)
          } else {
            Text(
              !b.wifiReady
                ? "等待 Wi-Fi" : b.checking ? "正在连接…" : b.dest == nil ? "连接自己的 Mac" : "点此重新连接"
            ).font(.subheadline).foregroundColor(.secondary)
          }
        }
        Spacer()
        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundColor(.secondary)
      }.padding(.vertical, 6)
    }
    .accessibilityLabel("接收设备，" + name)
  }

  var progressCard: some View {
    let photosOnly = !b.enabled && b.activeCollection == nil
    let total = b.job?.total ?? b.items.lazy.filter { !photosOnly || !$0.video }.count
    let done =
      b.job.map { $0.total - $0.items.count - $0.failed.count }
      ?? b.items.lazy.filter { (!photosOnly || !$0.video) && b.known($0) }.count
    let remaining = max(0, total - done)
    return VStack(alignment: .leading, spacing: 16) {
      HStack(alignment: .center, spacing: 22) {
        ZStack {
          Circle().stroke(Color.blue.opacity(0.12), lineWidth: 8)
          Circle().trim(from: 0, to: CGFloat(done) / CGFloat(max(1, total)))
            .stroke(Color.blue, style: StrokeStyle(lineWidth: 8, lineCap: .round)).rotationEffect(
              .degrees(-90))
          Text("\(100*done/max(1,total))%").font(.headline.monospacedDigit()).minimumScaleFactor(
            0.6)
        }.frame(width: 78, height: 78).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 6) {
          Text("已备份  \(done) 项").font(.headline.monospacedDigit())
          Text("剩余  \(remaining) 项").foregroundColor(.secondary).monospacedDigit()
        }
      }.padding(.vertical, 4)
      if let job = b.job {
        Text(b.message).font(.subheadline).foregroundColor(.secondary)
        if !b.wifiReady { Text("等待非计费 Wi-Fi").foregroundColor(.secondary) }
        if !b.throughput.isEmpty { Text(b.throughput).font(.caption) }
        if let end = job.policy.stopAt {
          Text(Date() < end ? "仅今天 · 午夜停止" : "本次授权已结束").font(.footnote)
        }
        Button {
          if b.running { b.pause() } else { Task { await b.start([], resume: true) } }
        } label: {
          Text(b.running ? "暂停备份" : job.items.isEmpty ? "仅重试失败项" : "继续备份").frame(
            maxWidth: .infinity
          ).padding(.vertical, 6)
        }.buttonStyle(.borderedProminent).disabled(
          !b.running && (!job.policy.active() || !b.wifiReady || !b.access))
        Button("取消剩余任务", role: .destructive) { cancelJob = true }.buttonStyle(.borderless)
      } else if b.scanning || b.checking {
        ProgressView(b.scanning ? "正在整理照片…" : "正在核对已备份项目…")
      } else if total == 0 {
        Text("当前没有可备份的项目").foregroundColor(.secondary)
      } else if remaining == 0 {
        Label("已全部备份", systemImage: "checkmark.circle.fill").foregroundColor(.green)
      } else {
        if !b.enabled && b.activeCollection == nil {
          Button {
            guard let end = AlbumPolicy.todayEnd() else { return }
            todayEnd = end
            todayPhotos = b.items.filter { !$0.video && !b.known($0) }
            target = b.pin
            todayConfirm = true
          } label: {
            Text("立即备份照片").frame(maxWidth: .infinity).padding(.vertical, 6)
          }
          .buttonStyle(.borderedProminent)
          .disabled(
            !b.wifiReady || b.running || b.free == nil
              || !b.items.contains { !$0.video && !b.known($0) })
          Text("仅今天 · 不含独立视频 · 午夜停止").font(.footnote).foregroundColor(.secondary)
        } else {
          Button("预览剩余项目") { review(matches.filter { !b.known($0) && !excluded.contains($0.id) }) }
            .buttonStyle(.borderedProminent).disabled(b.running || filter.uncertain)
        }
      }
    }.padding(.vertical, 8)
  }

  var body: some View {
    List {
      Section { receiver }
      if b.job != nil || (b.access && b.opened) {
        Section { progressCard }
        if !b.access { permission }
      } else {
        permission
        if !b.history.isEmpty { Text(b.history[0]).font(.subheadline).foregroundColor(.secondary) }
      }
      Section {
        if b.enabled || (b.opened && b.access && b.job == nil) {
          Toggle(
            "自动备份",
            isOn: Binding(
              get: { b.enabled },
              set: { value in
                if value {
                  target = b.pin
                  autoConfirm = true
                } else {
                  b.disable()
                }
              })
          ).disabled(
            !b.enabled
              && (b.free == nil || !b.wifiReady || b.running || b.checking || b.scanning
                || sceneIDs != nil || mode != 0 || filter.uncertain || matches.isEmpty)
          )
        }
        Label("仅 Wi-Fi 备份", systemImage: "wifi").foregroundColor(.secondary)
      }
      Section {
        if b.access && b.opened {
          row(.choose, "photo.on.rectangle", .blue)
          row(.search, "sparkles", .indigo)
        }
        row(.history, "clock", .orange)
        row(.settings, "gearshape.fill", .gray)
      }
    }
    .sheet(item: $page) { destination in
      NavigationView {
        List {
          switch destination {
          case .destination:
            Section {
              Text(name).font(.headline)
              if !b.management.isEmpty { Text(b.management == "online" ? "管理在线" : b.management) }
              if let free = b.free { Text("接收端可用 " + albumBytes(free)) }
              Button("重新核对") { b.reload() }.disabled(b.running || b.checking)
              NavigationLink("添加或切换接收设备") { AlbumPair() }.disabled(b.running || b.job != nil)
              Button("配对与接收设置") { panel = true }
              if let d = b.dest {
                DisclosureGroup("设备详情") {
                  Text("节点 " + d.node)
                  Text(d.cert).font(.caption)
                }
              }
            }
          case .choose:
            if b.access && b.opened { grid }
          case .search:
            if b.access && b.opened {
              filters
              scenes
              grid
            }
          case .history:
            if b.history.isEmpty { Text("暂无记录") }
            ForEach(b.history.indices, id: \.self) { Text(b.history[$0]) }
          case .settings:
            if b.auth == .limited || !b.access || !b.opened { permission }
            if b.access && b.opened {
              strategy
              summary
            } else {
              Text("在首页授权并浏览照片后，可调整备份选项。")
            }
          }
        }.navigationTitle(destination.rawValue)
          .toolbar { Button("完成") { page = nil } }
          .sheet(isPresented: $panel, onDismiss: { b.reload() }) {
            NavigationView {
              TransferPanel().navigationTitle("设备配对").toolbar { Button("完成") { panel = false } }
            }
          }
          .sheet(item: $preview) { item in previewPage(item) }
          .sheet(isPresented: $confirm) { confirmation }
      }.navigationViewStyle(.stack)
    }
    .confirmationDialog("停止本次任务？已完成的备份会保留。", isPresented: $cancelJob, titleVisibility: .visible) {
      Button("取消剩余任务", role: .destructive) { Task { await b.cancel() } }
      Button("返回", role: .cancel) {}
    }
    .onAppear { b.reload() }
    .onDisappear {
      stopScenes()
      b.forgetView()
    }
    .onChange(of: b.auth) { _ in
      page = nil
      inspecting?.cancel()
      stopScenes()
      confirm = false
      autoConfirm = false
      todayConfirm = false
      todayPhotos = []
      preview = nil
      batch = []
      excluded = []
      undoSelection = []
      filter = AlbumQuery()
      previous = AlbumQuery()
    }
    .onChange(of: model.exitIdentity) { _ in
      if b.job?.policy.stopAt != nil || b.job == nil {
        b.work?.cancel()
      } else {
        b.pause()
      }
      b.forgetView()
      batch = []
      confirm = false
      b.reload()
    }
    .sheet(isPresented: $confirm) { confirmation }
    .alert("今天备份 \(todayPhotos.count) 项？", isPresented: $todayConfirm) {
      if !todayPhotos.isEmpty {
        Button("立即备份") {
          let photos = todayPhotos
          let end = todayEnd
          let pin = target
          todayPhotos = []
          Task { await b.backupToday(photos, target: pin, end: end) }
        }
      }
      Button("取消", role: .cancel) { todayPhotos = [] }
    } message: {
      Text("接收位置：\(name) · 接收的照片。范围为当前授权的全部可见照片，不使用手动筛选。仅本机原件，允许后台续传至手机当地午夜，不开启每日备份。")
    }
    .alert("开启自动备份？", isPresented: $autoConfirm) {
      Button("确认开启") { if b.pin == target { Task { await b.enable(filter) } } }
      Button("取消", role: .cancel) {}
    } message: {
      Text(
        filter.summary + " · " + (b.activeCollection.flatMap { b.albums[$0] } ?? "全部相簿") + " → "
          + name + "。自动范围不使用手动勾选，有限访问仅包含当前允许的项目。")
    }
  }
  @ViewBuilder var permission: some View {
    Section("照片访问") {
      if b.auth == .restricted {
        Text("系统限制了照片访问")
      } else if b.auth == .denied {
        Button("前往系统设置允许访问") {
          UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
        }
      } else if !b.opened || !b.access {
        Text("可仅允许部分照片。在本机筛选，只发送到你确认的设备。两端删除互不影响。")
        Button(b.access ? "浏览已授权照片" : "允许访问") {
          Task {
            if b.auth == .notDetermined {
              _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            b.opened = true
            b.reload()
          }
        }
      } else if b.auth == .limited {
        Button("仅显示已允许的照片 · 增选") {
          var vc = UIApplication.shared.connectedScenes.compactMap {
            ($0 as? UIWindowScene)?.keyWindow
          }.first?.rootViewController
          while let top = vc?.presentedViewController { vc = top }
          if let vc = vc {
            PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: vc) { _ in
              Task { @MainActor in b.reload() }
            }
          }
        }
      }
    }
  }
  var summary: some View {
    Section("本次范围") {
      if b.scanning { ProgressView("正在索引 \(b.items.count) 项") }
      Text(
        "已备份 \(b.completedCount) · 待补传 \(b.missingCount) · 待核对 \(max(0,b.items.count-b.completedCount-b.missingCount))"
      )
      if let date = b.lastCheck { Text("最近核对 " + date.formatted()).font(.caption) }
      if b.free != nil && !b.checking && !b.items.isEmpty {
        Button("从接收端恢复备份记录") {
          review(matches.filter { !b.known($0) && !excluded.contains($0.id) }, restoring: true)
        }.disabled(b.running || b.scanning || b.job != nil || filter.uncertain || matches.isEmpty)
        Text("更换或重装手机后，在预览中核算容量与重复项。仅核对已选原件的摘要，匹配后重建记录，不上传原件。").font(.caption)
      }
      Button("重新核对") { b.reload() }.disabled(b.running || b.checking)
      Button(b.activeCollection == nil ? "备份剩余" : "备份本相簿剩余") {
        review(matches.filter { !b.known($0) && !excluded.contains($0.id) })
      }.disabled(
        b.job != nil || b.scanning || matches.isEmpty || filter.uncertain
          || b.completedCount == b.items.count)
    }
  }
  var filters: some View {
    Section("在本机智能筛选") {
      TextField("去年十月在东京拍的视频，去掉录屏", text: $text)
      Text("可用系统键盘听写，听写是否联网取决于系统设置。解析在本机完成。").font(.caption)
      Button("解析条件") {
        previous = filter
        var words = text
        let albums = b.albums.filter { !$0.value.isEmpty && words.contains("相簿" + $0.value) }
        if albums.count == 1, let (id, title) = albums.first {
          b.activeCollection = id
          words = words.replacingOccurrences(of: "相簿" + title, with: "")
          b.items = []
          b.reload()
        }
        filter = albums.count == 1 && words.isEmpty ? AlbumQuery() : AlbumQuery.parse(words)
        details = true
      }
      if filter.uncertain {
        Text("部分条件无法确定，请改写或手动设置。未自动扩大范围。")
        Button("保留已识别条件，手动补选") {
          filter.uncertain = false
          details = true
        }
      }
      HStack {
        ForEach([7, 30, 90], id: \.self) { n in
          Button("近\(n)天") {
            previous = filter
            filter = AlbumQuery.parse("最近\(n)天")
          }
        }
      }.buttonStyle(.borderless)
      DisclosureGroup("编辑条件 · " + filter.media.rawValue, isExpanded: $details) {
        Picker("媒体", selection: $filter.media) {
          ForEach(AlbumQuery.Media.allCases, id: \.self) { Text($0.rawValue) }
        }
        Picker("相簿", selection: $b.activeCollection) {
          Text("全部相簿").tag(nil as String?)
          ForEach(b.albums.keys.sorted(), id: \.self) { key in
            Text(b.albums[key] ?? "").tag(Optional(key))
          }
        }.onChange(of: b.activeCollection) { _ in
          b.items = []
          b.reload()
        }
        Picker("状态", selection: $mode) {
          Text("全部").tag(0)
          Text("已备份").tag(1)
          Text("待核对").tag(2)
        }
        Toggle("收藏", isOn: $filter.favorite)
        Toggle("排除截图", isOn: $filter.omitScreens)
        Toggle("排除录屏", isOn: $filter.omitRecordings)
        Toggle("上次以来未核实", isOn: $filter.missing)
        if let area = filter.nearby {
          Stepper(
            "拍摄点附近 \(Int(area.kilometers)) 公里",
            value: Binding(
              get: { filter.nearby?.kilometers ?? 5 }, set: { filter.nearby?.kilometers = $0 }),
            in: 1...100)
          Button("清除拍摄点") { filter.nearby = nil }
        } else {
          Text("长按带定位的缩略图，可查找同一拍摄点附近的照片。位置仅在本机计算。").font(.caption)
        }
        Toggle("东京中心约 30 公里", isOn: $filter.tokyo)
        Toggle("杭州西湖约 4 公里", isOn: $filter.westLake)
        Toggle("无拍摄日期", isOn: $filter.undated)
        Toggle("无定位（\(b.items.filter{$0.lat==nil}.count)）", isOn: $filter.noLocation)
        DatePicker(
          "起始日期",
          selection: Binding(
            get: { filter.from ?? Date() },
            set: { filter.from = Calendar.current.startOfDay(for: $0) }), displayedComponents: .date
        )
        DatePicker(
          "结束日期",
          selection: Binding(
            get: { filter.until?.addingTimeInterval(-1) ?? Date() },
            set: {
              filter.until = Calendar.current.date(
                byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: $0))
            }), displayedComponents: .date)
        Button("清除条件") {
          previous = filter
          filter = AlbumQuery()
          mode = 0
        }
        Button("撤销上次解析") { filter = previous }
      }
      if let a = filter.from, let z = filter.until {
        Text(
          a.formatted(date: .numeric, time: .omitted) + " 至 "
            + z.addingTimeInterval(-1).formatted(date: .numeric, time: .omitted))
      }
      Text(filter.summary).font(.footnote)
      if filter.nearby != nil || filter.tokyo || filter.westLake { Text("无定位的项目不参与地点匹配") }

    }
  }
  func day(_ item: AlbumItem) -> String {
    item.date?.formatted(date: .numeric, time: .omitted) ?? "日期未知"
  }
  var grid: some View {
    let list = matches
    let selected = list.filter { !excluded.contains($0.id) }
    let groups = Dictionary(grouping: list.prefix(limit), by: day)
    return Section("匹配 \(list.count) · 已选 \(selected.count)") {
      if list.isEmpty {
        Text("没有匹配项目，请放宽条件")
      } else {
        HStack {
          Button("全选") {
            undoSelection = excluded
            excluded.subtract(list.map(\.id))
          }
          Button("反选") {
            undoSelection = excluded
            excluded.formSymmetricDifference(list.map(\.id))
          }
          Button("撤销") { excluded = undoSelection }
        }.buttonStyle(.borderless)
        Button("预览备份 · \(selected.count) 项") { review(selected) }.disabled(
          selected.isEmpty || b.job != nil || b.scanning)
        DisclosureGroup("逐项选择 · 长按预览", isExpanded: $showingGrid) {
          Toggle("滑动多选", isOn: $slide)
          ForEach(
            groups.keys.sorted {
              (groups[$0]?.first?.date ?? .distantPast) > (groups[$1]?.first?.date ?? .distantPast)
            }, id: \.self
          ) { date in
            Text(date)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 82))], spacing: 5) {
              ForEach(groups[date] ?? []) { item in tile(item) }
            }
            .coordinateSpace(name: date)
            .onPreferenceChange(TileFrames.self) { new in frames.merge(new) { _, v in v } }
            .gesture(
              DragGesture(minimumDistance: 8, coordinateSpace: .named(date)).onChanged { value in
                guard
                  let item = groups[date]?.first(where: {
                    frames[$0.id]?.contains(value.location) == true
                  })
                else { return }
                if dragging == nil {
                  undoSelection = excluded
                  dragging = !excluded.contains(item.id)
                }
                if dragging == true { excluded.insert(item.id) } else { excluded.remove(item.id) }
              }.onEnded { _ in dragging = nil }, including: slide ? .all : .subviews)
          }
          if limit < list.count { Button("显示更多") { limit += 120 } }
        }
      }
    }
  }
  func tile(_ i: AlbumItem) -> some View {
    AlbumTile(item: i).aspectRatio(1, contentMode: .fit)
      .overlay(alignment: .topTrailing) {
        Image(systemName: excluded.contains(i.id) ? "circle" : "checkmark.circle.fill")
          .foregroundColor(.white).background(Color.blue.clipShape(Circle()))
      }
      .overlay(alignment: .bottomLeading) {
        if i.video || i.live {
          Image(systemName: i.video ? "video.fill" : "livephoto").foregroundColor(.white)
        }
      }
      .background(
        GeometryReader { geo in
          Color.clear.preference(key: TileFrames.self, value: [i.id: geo.frame(in: .named(day(i)))])
        }
      )
      .onTapGesture {
        undoSelection = excluded
        excluded.formSymmetricDifference([i.id])
      }
      .onLongPressGesture { preview = i }
      .accessibilityLabel(
        day(i) + (i.video ? "视频" : "照片") + (excluded.contains(i.id) ? "未选" : "已选")
      )
      .accessibilityAddTraits(.isButton)
      .accessibilityAction { excluded.formSymmetricDifference([i.id]) }
      .accessibilityAction(named: "预览") { preview = i }
  }
  var strategy: some View {
    Section("备份选项") {
      Group {
        Toggle("包含实况照片的配对视频", isOn: $b.policy.pairs)
        Label("仅在非计费 Wi-Fi 下备份", systemImage: "wifi")
        Toggle("仅充电时", isOn: $b.policy.power)
        Toggle("允许下载 iCloud 原件", isOn: $b.policy.cloud)
        Text("下载会占用流量与本机空间。低数据模式下暂停。").font(.caption)
      }.disabled(b.enabled || b.running)
      Text("自动备份由系统择机执行，不保证锁屏持续运行。").font(.footnote)
    }
  }
  @State var inspecting: Task<Void, Never>?
  @State var measured = [String: Int64]()
  @State var measureMessage = ""
  func inspect(_ items: [AlbumItem]) {
    let policy = b.policy
    let receiver = b.dest
    measured = [:]
    inspecting = Task {
      let client = AlbumClient()
      defer { client.close() }
      var seen = Set<String>()
      var errors = 0
      var restored = 0
      for (index, item) in items.enumerated() {
        if Task.isCancelled { return }
        do {
          let resources = try await AlbumTransfer.shared.inspect(
            item, policy: policy, monitor: b.monitor)
          try Task.checkCancellation()
          var sizes = [String: Int64]()
          for entry in resources { sizes[entry.digest] = entry.size }
          let hashes = Array(sizes.keys)
          var existing = Set<String>()
          if let d = receiver, d.pin == target, b.pin == target,
            b.free != nil && policy.allows(b.monitor.currentPath)
          {
            let (free, flags) = try await client.check(d, hashes)
            try Task.checkCancellation()
            guard b.pin == d.pin else { throw AlbumError.changed }
            b.free = free
            existing = Set(zip(hashes, flags).compactMap { $0.1 ? $0.0 : nil })
            if existing.count == hashes.count {
              let stamp = item.stamp + (item.live && !policy.pairs ? ".still" : "")
              let receipt = AlbumReceipt(
                hashes: hashes, bytes: sizes.values.reduce(0, +), time: Date(), resources: resources
              )
              try await b.store.receipt(d.pin, stamp, receipt)
              try Task.checkCancellation()
              guard b.pin == d.pin else { throw AlbumError.changed }
              restored += 1
              b.receipts[stamp] = receipt
              b.verified.insert(stamp)
            }
          }
          measured[item.stamp] = sizes.filter {
            !seen.contains($0.key) && !existing.contains($0.key)
          }.values.reduce(0, +)
          seen.formUnion(hashes)
        } catch { errors += 1 }
        if Task.isCancelled { return }
        measureMessage = "已检查 \(index+1)/\(items.count) 项 · 已匹配 \(restored) 项 · 无法核算 \(errors) 项"
      }
      inspecting = nil
    }
  }
  @State var restoring = false
  func review(_ list: [AlbumItem], restoring: Bool = false) {
    self.restoring = restoring
    guard !list.isEmpty else {
      b.message = "没有待备份的已选项目"
      return
    }
    reviewLabel = filter.summary + (sceneIDs == nil ? "" : " · " + scene.rawValue)
    measured = [:]
    measureMessage = ""
    batch = list
    target = b.pin
    confirm = true
  }
  var confirmation: some View {
    let todo = batch.filter { !b.known($0) }
    let videos = todo.filter(\.video).count
    let estimates = todo.compactMap { measured[$0.stamp] }
    let size = estimates.reduce(Int64(0), +)
    let short = size > (b.free ?? .max)
    return NavigationView {
      Form {
        Section("接收设备") {
          Text(name)
          if b.checking {
            ProgressView("正在核对接收设备")
          } else if let n = b.free {
            Text("可用 " + albumBytes(n))
          } else {
            Text("请先连接接收设备，并返回重新核对")
          }
        }
        Text(reviewLabel)
        Text(b.policy.pairs ? "包含实况照片配对视频" : "跳过实况照片配对视频")
        Text(b.policy.cloud ? "允许下载 iCloud 原件" : "仅本机原件")
        Section("已选 \(batch.count) · 跳过 \(batch.count-todo.count)") {
          Text("待核对 · 照片 \(todo.count-videos) · 视频 \(videos)")
          if !estimates.isEmpty { Text("已知大小 " + albumBytes(size)) }
          if !measureMessage.isEmpty { Text(measureMessage) }
          if inspecting != nil {
            Button("停止核算") {
              inspecting?.cancel()
              inspecting = nil
            }
          } else if !todo.isEmpty {
            Button("核算容量与重复项") { inspect(todo) }.disabled(b.checking)
            Text("只读取所选原件。若接收端可用，将向已配对设备核对摘要，不发送照片。").font(.footnote)
          }
          if short { Text("接收设备空间不足，请减少选择。") }
          if estimates.count < todo.count {
            Text("另有 \(todo.count-estimates.count) 项大小未知，将逐项核对。重复内容不会重传。")
          }
        }
        if !restoring {
          Button("开始备份 · \(todo.count) 项") {
            guard target == b.pin else { return }
            confirm = false
            Task { await b.start(todo, filter: filter) }
          }.disabled(
            !b.wifiReady || !b.access || inspecting != nil || b.checking || short || todo.isEmpty
              || target.isEmpty
              || target != b.pin
              || (b.free ?? 0) <= 0
              || b.running
              || b.job != nil)
        } else {
          Text("仅恢复已匹配的记录，不会发送原件。")
        }
      }.onDisappear {
        inspecting?.cancel()
        inspecting = nil
      }.navigationTitle(restoring ? "恢复备份记录" : "确认备份").toolbar {
        Button("返回修改") { confirm = false }
      }
    }
  }
}
