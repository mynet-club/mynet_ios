import SwiftUI

struct SheetHost: View {
    @ObservedObject var model: AppModel
    let sheet: AppSheet
    private var peerSheet: Bool {
        if case .peerDetail = sheet { return true }
        return false
    }

    var body: some View {
        Group {
            switch sheet {
            case .routeMode: RouteModePicker(model: model)
            case .proxyExit: ProxyExitPicker(model: model)
            case .cleanDns: CleanDnsPicker(model: model)
            case .deviceSwitcher: DeviceSwitcher(model: model)
            case .peerDetail(let p): PeerDetailView(model: model, snapshot: p)
            case .appPicker: AppPickerView(model: model)
            }
        }
        .background((peerSheet ? Color(uiColor: .systemGroupedBackground) : Color(hex: "#F8FAFC")).ignoresSafeArea())
        .overlay(alignment: .bottom) {
            if let toast = model.toastText {
                ToastBanner(text: toast)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 40)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.toastText)
        .preferredColorScheme(peerSheet ? nil : .light)
    }
}

// MARK: - Quick route mode

struct RouteModePicker: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("快速配置路由模式")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(Palette.textPrimary)
                Text("选择模式后将自动重连使路由与 DNS 生效")
                    .font(.system(size: 12))
                    .foregroundColor(Palette.textSecondary)
                    .padding(.top, 4)
                    .padding(.bottom, 12)

                ForEach(GnbRouteMode.allCases, id: \.rawValue) { mode in
                    ExitCardView(
                        title: mode.title,
                        subtitle: mode.description(region: model.region),
                        badgeText: mode == .bypassLan ? "推荐" : nil,
                        badgeBg: Palette.greenSoft,
                        badgeFg: Palette.greenDark,
                        selected: model.selectedMode == mode
                    ) {
                        model.applyRouteMode(mode)
                        model.sheet = nil
                    }
                    .padding(.bottom, 8)
                }

                Button("取消") { model.sheet = nil }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 42))
                    .padding(.top, 4)
            }
            .padding(16)
        }
    }
}

// MARK: - Proxy exit picker

struct ProxyExitPicker: View {
    @ObservedObject var model: AppModel
    @State private var offlineExpanded = false
    @State private var grants: [String: AppModel.ExitGrant] = [:]
    @State private var grantScope = ""
    @State private var loadError = false

    var body: some View {
        let result = model.exitCandidates()
        let cloud = model.loggedIn
        let valid = grantScope == model.exitIdentity
        let usable = result.usable.filter { !cloud || (valid && grants[$0.id]?.allowed == true) }
        let offline = result.offline.filter { !cloud || (valid && grants[$0.id]?.allowed == true) }
        let shown = Set((usable + offline).map(\.id))
        let unavailable = cloud && valid ? grants.keys.filter { !shown.contains($0) }.sorted() : []
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("选择代理出口")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(Palette.textPrimary)
                Text(!cloud ? "本地代理配置 · 未核验账号加速权限" :
                     !valid ? "正在核验出口权限…" :
                     loadError ? "无法核验出口权限，请检查登录状态后重试" :
                     "仅列出当前设备获准使用的出口。普通节点可互访，但不能作为账号加速出口。")
                    .font(.system(size: 12))
                    .foregroundColor(Palette.textSecondary)
                    .padding(.top, 4)
                    .padding(.bottom, 12)

                ExitCardView(
                    title: "直连模式（关闭代理出口）",
                    subtitle: "公网流量直接从本机发出，不经过出口节点",
                    badgeText: "直连",
                    badgeBg: Palette.slateSoft,
                    badgeFg: Color(hex: "#475569"),
                    selected: model.proxyExitId.isEmpty
                ) {
                    model.applyProxyExit(enable: false, nodeId: nil, vip: nil)
                    model.sheet = nil
                }
                .padding(.bottom, 8)

                if usable.isEmpty {
                    ExitCardView(
                        title: "暂无在线可用出口节点",
                        subtitle: cloud ? "请检查设备授权、绑定与连接状态" : model.running ? "当前没有在线可达的对端节点，请等待节点上线或检查网络" : "请先同步配置或连接组网",
                        badgeText: nil,
                        badgeBg: Palette.slateSoft,
                        badgeFg: Palette.textSecondary,
                        selected: false,
                        enabled: false
                    )
                } else {
                    ForEach(usable) { c in
                        let p = c.peer
                        let badge = badgeText(c)
                        ExitCardView(
                            title: cloud ? (grants[p.id]?.name ?? p.id) : model.displayNodeName(p.id),
                            subtitle: "\(p.ip)\(latencyPart(p)) · ID \(p.id)",
                            badgeText: badge.text,
                            badgeBg: badge.bg,
                            badgeFg: badge.fg,
                            selected: p.id == model.proxyExitId
                        ) {
                            model.applyProxyExit(enable: true, nodeId: p.id, vip: p.ip)
                            model.sheet = nil
                        }
                        .padding(.bottom, 8)
                    }
                }

                ForEach(unavailable, id: \.self) { id in
                    if let grant = grants[id] {
                        Text(grant.name + " · " + grant.reason).font(.footnote).padding(.vertical, 6)
                    }
                }
                if !offline.isEmpty {
                    Button(action: { offlineExpanded.toggle() }) {
                        Text(offlineExpanded
                             ? "离线不可用节点 (\(offline.count))  ▾ 收起"
                             : "离线不可用节点 (\(offline.count))  ▸ 展开")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Palette.textMuted)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)

                    if offlineExpanded {
                        ForEach(offline) { c in
                            let p = c.peer
                            ExitCardView(
                                title: model.displayNodeName(p.id),
                                subtitle: "\(p.ip) · 当前不可达，无法作为出口",
                                badgeText: "离线",
                                badgeBg: Palette.slateSoft,
                                badgeFg: Palette.textSecondary,
                                selected: false,
                                enabled: false
                            )
                            .padding(.bottom, 8)
                        }
                    }
                }

                Button("取消") { model.sheet = nil }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 42))
                    .padding(.top, 4)
            }
            .padding(16)
        }
        .task(id: model.exitIdentity) {
            let identity = model.exitIdentity
            grantScope = ""
            grants = [:]
            guard model.loggedIn else { return }
            let result = await model.exitGrants()
            guard !Task.isCancelled, identity == model.exitIdentity else { return }
            grants = result ?? [:]
            loadError = result == nil
            grantScope = identity
        }
    }

    private func latencyPart(_ p: PeerInfo) -> String {
        guard model.running, let delay = p.displayRTT else { return "" }
        return " · \(delay)ms"
    }

    private func badgeText(_ c: AppModel.ExitCandidate) -> (text: String, bg: Color, fg: Color) {
        let p = c.peer
        let text: String
        if p.transport == "utc_tcp" && p.online { text = p.linkLabel }
        else if c.recommended && model.running {
            text = "推荐 · \(p.direct ? "直连" : "中继")"
        } else if c.recommended {
            text = "推荐出口"
        } else if model.running && p.direct {
            text = "在线 · 直连"
        } else if model.running {
            text = "在线 · 中继"
        } else {
            text = "已配置"
        }
        let strong = p.direct || c.recommended
        return (text, strong ? Palette.greenSoft : Palette.blueSoft2, strong ? Palette.greenDark : Palette.blueDark)
    }
}

// MARK: - Clean DNS picker

struct CleanDnsPicker: View {
    @ObservedObject var model: AppModel
    @State private var customInput = ""

    private struct DnsPreset: Identifiable {
        let id = UUID()
        let title: String
        let desc: String
        let value: String
    }

    private let presets: [DnsPreset] = [
        DnsPreset(title: "海外公共 DNS（默认）", desc: "1.1.1.1, 8.8.8.8 · 走代理出口防污染", value: ""),
        DnsPreset(title: "Cloudflare + Quad9", desc: "1.1.1.1, 9.9.9.9 · 走代理出口防污染", value: "1.1.1.1, 9.9.9.9"),
        DnsPreset(title: "国内干净递归 DNS", desc: "221.216.138.69 · 仅用于国内自建/干净节点", value: "221.216.138.69"),
    ]

    private var current: String {
        model.customDns.trimmingCharacters(in: .whitespaces)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("设置出口 DNS（防污染）")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(Palette.textPrimary)
                Text("智能分流下：国内域名直连 223.5.5.5（保留国内 CDN），国际/代理域名走下方所选海外 DNS（经出口隧道）")
                    .font(.system(size: 12))
                    .foregroundColor(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                    .padding(.bottom, 12)

                ForEach(presets) { p in
                    let isSelected = (p.value.isEmpty && current.isEmpty) ||
                        (!p.value.isEmpty && current.replacingOccurrences(of: " ", with: "") == p.value.replacingOccurrences(of: " ", with: ""))
                    ExitCardView(
                        title: p.title,
                        subtitle: p.desc,
                        badgeText: p.value.isEmpty ? "默认" : "预设",
                        badgeBg: p.value.isEmpty ? Palette.greenSoft : Palette.slateSoft,
                        badgeFg: p.value.isEmpty ? Palette.greenDark : Color(hex: "#475569"),
                        selected: isSelected
                    ) {
                        if model.applyCleanDns(p.value, label: p.title) {
                            model.sheet = nil
                        }
                    }
                    .padding(.bottom, 8)
                }

                Text("自定义 DNS")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Color(hex: "#475569"))
                    .padding(.horizontal, 2)
                    .padding(.top, 6)
                    .padding(.bottom, 6)

                TextField("自定义 IPv4 DNS，多个用逗号分隔（如 1.1.1.1, 8.8.8.8）", text: $customInput)
                    .font(.system(size: 13))
                    .keyboardType(.numbersAndPunctuation)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.white)
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Palette.border, lineWidth: 1))
                    )

                HStack(spacing: 8) {
                    Button("取消") { model.sheet = nil }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 42))
                    Button("保存自定义") {
                        let raw = customInput.trimmingCharacters(in: .whitespaces)
                        if raw.isEmpty {
                            if model.applyCleanDns("", label: "默认干净 DNS") { model.sheet = nil }
                        } else {
                            let tokens = raw.split(whereSeparator: { $0 == "," || $0 == " " }).map { String($0) }
                            let cleaned = tokens.joined(separator: ", ")
                            if model.applyCleanDns(cleaned, label: cleaned) { model.sheet = nil }
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 42))
                }
                .padding(.top, 12)
            }
            .padding(16)
        }
        .onAppear {
            if customInput.isEmpty { customInput = model.customDns }
        }
    }
}

// MARK: - Device switcher

struct DeviceSwitcher: View {
    @ObservedObject var model: AppModel
    @State private var showAll = false
    @State private var takeoverTarget: CloudNodeItem?

    var body: some View {
        if !model.loggedIn {
            loggedOutView
        } else {
            loggedInView
        }
    }

    private var loggedOutView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("切换 / 添加设备")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(Palette.textPrimary)
                Text("当前未登录账号。你可以扫码绑定新设备，或先登录账号从云端选择空闲节点。")
                    .font(.system(size: 13))
                    .foregroundColor(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("扫码绑定") {
                    model.sheet = nil
                    model.showScanner = true
                }
                .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 44))
                Button("去登录账号") {
                    model.sheet = nil
                    model.switchSettingsSubTab(0)
                }
                .buttonStyle(PrimaryButtonStyle(bg: Palette.blueSoft2, fg: Palette.blueInk, radius: 10, height: 44))
                Button("取消") { model.sheet = nil }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 44))
            }
            .padding(16)
        }
    }

    private var loggedInView: some View {
        let nodes = model.cloudNodes()
        let currentNodeId = model.nodeId
        let availableOrCurrent = nodes.filter { $0.nodeId == currentNodeId || $0.isAvailable }
        let inUseOthers = nodes.filter { $0.nodeId != currentNodeId && !$0.isAvailable }
        let visible = showAll ? nodes : availableOrCurrent
        return ZStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("选择或切换设备")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(Palette.textPrimary)
                    Text(showAll
                         ? "显示全部 \(nodes.count) 台设备（接管「使用中」节点需二次确认）"
                         : "默认仅显示当前设备与空闲可用节点（\(availableOrCurrent.count) 台），已隐藏 \(inUseOthers.count) 台已配置 / 在线设备以防误抢")
                        .font(.system(size: 12.5))
                        .foregroundColor(Color(hex: "#475569"))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                        .padding(.bottom, 12)

                    if visible.isEmpty {
                        Text("当前没有空闲未配置节点。\n建议在控制台新建一个手机节点，或展开下方全部列表接管已有节点。")
                            .font(.system(size: 12.5))
                            .foregroundColor(Palette.textSecondary)
                            .padding(.horizontal, 4)
                            .padding(.top, 8)
                            .padding(.bottom, 12)
                    } else {
                        ForEach(visible) { item in
                            DeviceRow(item: item, isCurrent: item.nodeId == currentNodeId) {
                                if item.nodeId == currentNodeId {
                                    model.showToast("当前已绑定此设备")
                                    model.sheet = nil
                                } else if item.isInUse {
                                    takeoverTarget = item
                                } else {
                                    model.claimCloudNode(item)
                                }
                            }
                            .padding(.bottom, 8)
                        }
                    }

                    if !inUseOthers.isEmpty {
                        Button(action: { showAll.toggle() }) {
                            Text(showAll
                                 ? "▴ 仅显示空闲可用节点"
                                 : "▾ 展开全部节点（含 \(inUseOthers.count) 台已配置 / 在线设备）")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(hex: "#475569"))
                                .frame(maxWidth: .infinity)
                                .frame(height: 38)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: "#F1F5F9")))
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                    }

                    HStack(spacing: 8) {
                        Button("扫码绑定") {
                            model.sheet = nil
                            model.showScanner = true
                        }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 42))
                        Button("关闭") { model.sheet = nil }
                            .buttonStyle(PrimaryButtonStyle(bg: Palette.blueSoft2, fg: Palette.blueInk, radius: 10, height: 42))
                    }
                    .padding(.top, 14)
                }
                .padding(16)
            }

            if let item = takeoverTarget {
                takeoverConfirmOverlay(item)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: takeoverTarget?.nodeId)
    }

    private func takeoverConfirmOverlay(_ item: CloudNodeItem) -> some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                Text("高危操作：确认取代该节点？")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(Palette.red)
                Text("节点「\(item.name)」当前处于【\(item.statusLabel)】状态，可能正被其他设备使用。\n\n强行接管将在本机重新生成密钥并覆盖云端公钥，原设备将立即断网失效。\n\n确定要取代并绑定到本机吗？")
                    .font(.system(size: 13))
                    .foregroundColor(Palette.textBody)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("取消") { takeoverTarget = nil }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 42))
                    Button("确认取代") {
                        let target = item
                        takeoverTarget = nil
                        model.sheet = nil
                        model.claimCloudNode(target)
                    }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.red, radius: 10, height: 42))
                }
                .padding(.top, 2)
            }
            .padding(18)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: Color.black.opacity(0.18), radius: 20, y: 8)
            )
            .padding(.horizontal, 20)
        }
    }
}

private struct DeviceRow: View {
    let item: CloudNodeItem
    let isCurrent: Bool
    let onTap: () -> Void

    var body: some View {
        let bg: Color = isCurrent ? Palette.greenSoft : (item.isAvailable ? Palette.blueSoft : Color(hex: "#FFF7ED"))
        let badgeColor: Color = isCurrent ? Palette.greenDark : (item.isAvailable ? Palette.blueDark : Palette.orange)
        let badgeText: String = isCurrent ? "当前本机" : (item.isAvailable ? "可用" : item.statusLabel)
        Button(action: onTap) {
            HStack(alignment: .center, spacing: 8) {
                DeviceTile(profile: item, name: item.name, isSelf: isCurrent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(Palette.textPrimary)
                    Text("IP: \(item.virtualIp.isEmpty ? "待分配" : item.virtualIp) · ID \(item.nodeId)")
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(hex: "#475569"))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(badgeText)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(badgeColor)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(bg))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Peer detail

struct PeerDetailView: View {
    @ObservedObject var model: AppModel
    let snapshot: PeerInfo
    private var peer: PeerInfo {
        if snapshot.id == model.nodeId { return snapshot }
        if model.running, let current = model.peers.first(where: { $0.id == snapshot.id }) { return current }
        var stale = snapshot
        stale.direct = false
        stale.connectionStatus = "disconnected"
        return stale
    }

    private var isSelf: Bool { peer.id == model.nodeId }
    private var name: String { model.displayNodeName(peer.id) }


    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(isSelf ? "本机设备详情" : "互联设备详情")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.primary)
                    .padding(.bottom, 8)

                VStack(spacing: 0) {
                    detailRow("设备", name != peer.id ? name : "未命名设备")
                    detailRow("节点 ID", peer.id.isEmpty ? "-" : peer.id)
                    detailRow("虚拟 IP", peer.ip.isEmpty ? "-" : peer.ip)
                    if !isSelf {
                        detailRow("设备心跳", model.cloudNodesCache.first { $0.nodeId == peer.id }?.managementLabel ?? "管理未知")
                        detailRow("链路", peer.pathBadgeCode + " · " + peer.pathFullLabel)
                        if peer.pathBadgeCode == "T" { detailRow("底层链路", peer.connectionStatus) }
                        if peer.pathBadgeCode == "L" { detailRow("LAN2", "当前端点已验证") }
                        if let ms = peer.displayRTT { detailRow("延迟", "\(ms)ms") }
                        if peer.pathBadgeCode != "N", let rate = model.peerRates[peer.id] { detailRow("速率", rate) }
                    }
                    detailRow("收 / 发", "↓\(fmtBytes(peer.rx))  ↑\(fmtBytes(peer.tx))")
                    if isSelf {
                        detailRow("隧道", model.running ? "运行中 · utun" : "未运行")
                        detailRow("路由模式", model.selectedMode.title)
                        detailRow("网关", model.gatewayHost.isEmpty ? "-" : model.gatewayHost)
                        detailRow("心跳上报", model.heartbeatOk ? "正常" + (model.lastHeartbeatAt > 0 ? " · \(fmtAgo(model.lastHeartbeatAt))" : "") : (model.lastError.isEmpty ? "尚未上报" : "失败"))
                        if !model.observedIp.isEmpty { detailRow("公网出口", model.observedIp) }
                        if model.bundleRevision > 0 { detailRow("配置版本", "rev \(model.bundleRevision)") }
                        if !model.email.isEmpty { detailRow("账号", model.email) }
                    }
                }
                .cardStyle(fill: Color(uiColor: .secondarySystemGroupedBackground))

                Button("关闭") { model.sheet = nil }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 42))
                    .padding(.top, 14)
            }
            .padding(16)
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(value)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.primary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 7)
    }
}

// MARK: - App picker

struct AppPickerView: View {
    @ObservedObject var model: AppModel
    @State private var search = ""
    @State private var picked: Set<String> = []

    private var filtered: [MockAppItem] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return model.mockApps }
        return model.mockApps.filter { $0.name.lowercased().contains(q) || $0.package.lowercased().contains(q) }
    }

    var body: some View {
        let title = model.appProxyMode == .allow ? "选择走隧道的应用" : "选择不走隧道的应用"
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(Palette.textPrimary)
                Text("已选 \(picked.count) 个应用 · 共 \(model.mockApps.count) 个·点击行即可勾选")
                    .font(.system(size: 12.5))
                    .foregroundColor(Color(hex: "#475569"))
                    .padding(.top, 4)
                    .padding(.bottom, 8)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(Palette.textMuted)
                    TextField("搜索应用名或包名", text: $search)
                        .font(.system(size: 13.5))
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(hex: "#F1F5F9")))
                .padding(.bottom, 8)

                if filtered.isEmpty {
                    Text("没有匹配的应用")
                        .font(.system(size: 13))
                        .foregroundColor(Palette.textMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 18)
                } else {
                    ForEach(filtered) { app in
                        let checked = picked.contains(app.package)
                        Button(action: {
                            if checked { picked.remove(app.package) } else { picked.insert(app.package) }
                        }) {
                            HStack(spacing: 10) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Palette.blueSoft2)
                                    Text(String(app.name.prefix(1)))
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundColor(Palette.blueDark)
                                }
                                .frame(width: 34, height: 34)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(app.name)
                                        .font(.system(size: 13.5, weight: .bold))
                                        .foregroundColor(Palette.textPrimary)
                                        .lineLimit(1)
                                    Text(app.package)
                                        .font(.system(size: 11))
                                        .foregroundColor(Palette.textMuted)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                    .font(.system(size: 18))
                                    .foregroundColor(checked ? Palette.blue : Palette.textMuted)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(checked ? Palette.blueSoft : Color.white))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 2)
                    }
                }

                HStack(spacing: 8) {
                    Button("取消") { model.sheet = nil }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 42))
                    Button("确定") {
                        model.selectedApps = picked
                        model.sheet = nil
                    }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 42))
                }
                .padding(.top, 12)
            }
            .padding(16)
        }
        .onAppear { picked = model.selectedApps }
    }
}
