import Foundation
import SwiftUI
import UIKit

enum AppProxyMode: Int, CaseIterable {
    case all = 0
    case allow = 1
    case deny = 2

    var label: String {
        switch self {
        case .all: return "全部应用"
        case .allow: return "仅选中应用"
        case .deny: return "排除选中应用"
        }
    }
}

struct CloudNodeItem: Identifiable, Equatable {
    let nodeId: String
    let name: String
    let virtualIp: String
    let statusCode: Int
    let statusLabel: String
    let isAvailable: Bool
    let isInUse: Bool
    var management = ""
    var heartbeat: Double = 0
    var hardware = ""
    var platform = ""

    var managementOnline: Bool {
        DeviceKind.online(management, heartbeat: heartbeat)
    }

    var managementLabel: String {
        let age = Date().timeIntervalSince1970 - heartbeat
        if managementOnline { return "管理在线" }
        if management == "offline" || (heartbeat > 0 && age > 180) { return "管理离线" }
        return "管理未知"
    }

    var id: String { nodeId }
}

struct MockAppItem: Identifiable, Equatable {
    let package: String
    let name: String
    var id: String { package }
}

struct ConfirmRequest: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
    let cancelTitle: String
    let destructive: Bool
    let onConfirm: () -> Void
}

enum AppSheet: Identifiable {
    case routeMode
    case proxyExit
    case cleanDns
    case deviceSwitcher
    case peerDetail(PeerInfo)
    case appPicker

    var id: String {
        switch self {
        case .routeMode: return "routeMode"
        case .proxyExit: return "proxyExit"
        case .cleanDns: return "cleanDns"
        case .deviceSwitcher: return "deviceSwitcher"
        case .peerDetail(let p): return "peer-\(p.id)"
        case .appPicker: return "appPicker"
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    // Navigation
    @Published var activeTab: Int = 0
    @Published var settingsSubTab: Int? = nil

    // Route policy (persisted)
    @Published var selectedMode: GnbRouteMode
    @Published var customDns: String
    @Published var customProxyDomains: String
    @Published var customDirectDomains: String
    @Published var appProxyMode: AppProxyMode = .all
    @Published var selectedApps: Set<String> = []

    // Agent / account state
    @Published var loggedIn: Bool = false
    @Published var email: String = ""
    @Published var nodeId: String = ""
    @Published var zoneLabel: String = ""
    @Published var gatewayHost: String = "gw.mynet.club"
    @Published var wsConnected: Bool = false
    @Published var heartbeatOk: Bool = false
    @Published var lastHeartbeatAt: TimeInterval = 0
    @Published var observedIp: String = ""
    @Published var bundleRevision: Int = 0
    @Published var lastError: String = ""
    @Published private(set) var probeIndexHint = ""
    @Published private(set) var probeSummary = ""
    @Published private(set) var probeEnabled = false
    @Published var hasConf: Bool = false

    // Tunnel runtime
    @Published var running: Bool = false
    @Published var waitingForReply = false
    @Published var reconnecting: Bool = false
    @Published var connectedSince: Date? = nil
    @Published var lastConnectedBundleRev: Int = 0
    @Published var virtualIp: String = ""
    @Published var peers: [PeerInfo] = []
    @Published var totalRx: UInt64 = 0
    @Published var totalTx: UInt64 = 0
    @Published var speedText: String = "0 B/s"
    @Published var offlineExpanded: Bool = false
    @Published var tunnelError: Bool = false

    // Proxy exit
    private var exitReception = ExitReception()
    @Published private var receivedFromExit = false
    @Published private var defaultExits: [StartupExit] = []
    @Published private var activeExitClient: Bool?
    @Published private var activeRouteMode: GnbRouteMode?
    @Published var proxyExitId: String = ""
    @Published var proxyExitVia: String = ""

    // Async operation result texts
    @Published var authResult: String = ""
    @Published var tokenResult: String = ""
    @Published var gatewayStatus: String = ""
    @Published var gatewayStatusIsError: Bool = false

    // Sheets / dialogs / toast
    @Published var sheet: AppSheet? = nil
    @Published var confirm: ConfirmRequest? = nil
    @Published var showScanner: Bool = false
    @Published var scannedToken: String? = nil
    @Published var toastText: String? = nil

    // Node name cache
    @Published private(set) var nodeNames: [String: String]
    let region: String
    let defaultGatewayHost = "gw.mynet.club"
    var gatewayPeerIds: Set<String> = []

    let mockApps: [MockAppItem] = [
        MockAppItem(package: "com.tencent.xin", name: "微信"),
        MockAppItem(package: "com.apple.mobilesafari", name: "Safari"),
        MockAppItem(package: "com.google.chrome.ios", name: "Chrome"),
        MockAppItem(package: "ph.telegra.Telegraph", name: "Telegram"),
        MockAppItem(package: "com.google.ios.youtube", name: "YouTube"),
        MockAppItem(package: "com.google.Gmail", name: "Gmail"),
        MockAppItem(package: "com.apple.maps", name: "地图"),
        MockAppItem(package: "com.apple.mobilemail", name: "邮件"),
        MockAppItem(package: "com.laiwang.DingTalk", name: "钉钉"),
        MockAppItem(package: "com.bytedance.ee.lark", name: "飞书"),
    ]

    @Published var logText: String = ""

    private let tunnel: TunnelManager
    private var agentState = AgentStateSnapshot()
    @Published private(set) var cloudNodesCache: [CloudNodeItem] = []
    private var rateSample: (session: String, time: Double, peers: [String: PeerInfo])?
    private(set) var peerRates: [String: String] = [:]

    private func updateRates(_ rows: [PeerInfo], session: String) {
        // The extension writes only changed samples, independently of the UI tick.
        guard let date = try? AppGroupPaths.peersJSONURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              (0...8).contains(Date().timeIntervalSince(date)) else {
            rateSample = nil
            peerRates = [:]
            return
        }
        let now = date.timeIntervalSince1970
        if rateSample?.session == session && rateSample?.time == now { return }
        let previous = rateSample
        rateSample = (session, now, Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new }))
        peerRates.removeAll(keepingCapacity: true)
        guard let old = previous, old.session == session else { return }
        let dt = now - old.time
        guard (0.25...10).contains(dt) else { return }
        for p in rows {
            guard let q = old.peers[p.id], p.ip == q.ip, p.pathBadgeCode != "N",
                  p.pathBadgeCode == q.pathBadgeCode, p.rx >= q.rx, p.tx >= q.tx else { continue }
            func rate(_ bytes: UInt64) -> String {
                fmtBytes(UInt64(min(Double(Int64.max / 2), Double(bytes) / dt))) + "/s"
            }
            peerRates[p.id] = "↓" + rate(p.rx - q.rx) + "  ↑" + rate(p.tx - q.tx)
        }
    }
    private var cloudNodesLoading = false
    private var lastCloudFetchAt = Date.distantPast
    private var lastAgentRefreshAt = Date.distantPast
    private var agentRefreshInFlight = false
    private var wasRunning = false
    private var waitingForCoreSince: TimeInterval?
    private var lastTickRx: UInt64 = 0
    private var lastTickTx: UInt64 = 0
    private var lastSampleAt: TimeInterval = 0
    private var toastWork: DispatchWorkItem?

    init() {
        let ud = UserDefaults.standard
        selectedMode = GnbRouteMode.from(ud.string(forKey: "route_mode") ?? "rule")
        customDns = ud.string(forKey: "custom_dns") ?? ""
        customProxyDomains = ud.string(forKey: "custom_proxy_domains") ?? ""
        customDirectDomains = ud.string(forKey: "custom_direct_domains") ?? ""
        proxyExitId = ud.string(forKey: "proxy_exit_id") ?? ""
        proxyExitVia = ud.string(forKey: "proxy_exit_via") ?? ""
        appProxyMode = AppProxyMode(rawValue: ud.integer(forKey: "app_proxy_mode")) ?? .all
        selectedApps = Set(ud.stringArray(forKey: "selected_apps") ?? [])
        region = SplitRoutingHelper.detectRegion()

        var names: [String: String] = [:]
        for (k, v) in ud.dictionaryRepresentation() {
            if k.hasPrefix("node_name_"), let s = v as? String, !s.isEmpty {
                names[String(k.dropFirst("node_name_".count))] = s
            }
        }
        nodeNames = names
        tunnel = TunnelManager()

        let fallbackConf = AppGroupPaths.confDirURL.appendingPathComponent("node.conf")
        hasConf = FileManager.default.fileExists(atPath: fallbackConf.path)

        Task { await bootstrap() }
    }

    // MARK: - Bootstrap & state sync

    private func bootstrap() async {
        try? AppGroupPaths.ensureDirectoriesExist()
        loadCustomDomainFiles()
        _ = await ensureAgentStarted()
        await refreshFromAgent()

        let gwRes = await LocalApiClient.getGateway()
        if gwRes.ok {
            let host = (gwRes.data?["host"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? extractHost(agentState.gateway)
            if !host.isEmpty { gatewayHost = host }
        } else if !agentState.gateway.isEmpty {
            gatewayHost = extractHost(agentState.gateway)
        }
        let zone = await fetchZoneLabel()
        if !zone.isEmpty { zoneLabel = zone }
        await refreshProxyPolicy()
        await prefetchNodeNames()
        syncTunnelState()
    }

    private func ensureAgentStarted() async -> [String: Any] {
        let home = AppGroupPaths.homeURL
        let dev = deviceName()
        let resp = await withCheckedContinuation { (cont: CheckedContinuation<[String: Any], Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let r = AgentBridge.ensureStarted(homeDir: home, defaultGateway: AgentBridge.defaultGateway, deviceName: dev)
                cont.resume(returning: r)
            }
        }
        return resp
    }

    private func deviceName() -> String {
        let model = UIDevice.current.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = model.replacingOccurrences(of: " ", with: "_")
        return safe.isEmpty ? "ios" : "Apple-\(safe)"
    }

    private func refreshFromAgent() async {
        var snap = await Task.detached { AgentBridge.getState() }.value
        if tunnel.vpnStatus == .connected, let live = GnbStatusStore.readStatus(),
           live.running, let uuid = live.uuid, String(uuid) == snap.nodeId,
           let sample = live.controlSample, (0...8).contains(Date().timeIntervalSince1970 - sample),
           let heartbeat = live.controlHeartbeat, let ws = live.controlWS {
            snap.heartbeatOk = heartbeat
            snap.lastHeartbeatAt = live.controlLastBeat ?? 0
            snap.wsConnected = ws
            if snap.lastError.hasPrefix("heartbeat:") { snap.lastError = "" }
            if live.controlTimeout == true { snap.lastError = "heartbeat: timeout" }
        }
        if agentState.generation != snap.generation || agentState.nodeId != snap.nodeId ||
            agentState.tenantId != snap.tenantId || agentState.loggedIn != snap.loggedIn {
            cloudNodesCache = []
            lastCloudFetchAt = .distantPast
            rateSample = nil
            peerRates = [:]
        }
        agentState = snap
        let settings = probeSettings(snap)
        probeEnabled = settings?.enabled ?? false
        let hint = settings?.automaticProbeHint ?? ""
        if hint != probeIndexHint { probeIndexHint = hint }
        let now = Int64(Date().timeIntervalSince1970)
        probeSummary = running ? (settings?.policySummary(now: now) ?? "") : ""
        #if DEBUG
        // Only aggregate counters for development builds. No peer or account identifiers.
        if let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let url = cache.appendingPathComponent("probe-diagnostics.json")
            if running && probeEnabled {
                let summary: [String: Any] = ["sample": now, "policy": probeSummary, "indexHint": probeIndexHint,
                    "rx": totalRx, "tx": totalTx, "measured": peers.filter { $0.direct }.count,
                    "heartbeat": snap.heartbeatOk, "ws": snap.wsConnected,
                    "lastBeat": snap.lastHeartbeatAt,
                    "timeout": !snap.heartbeatOk && snap.lastError.hasPrefix("heartbeat:") &&
                        (snap.lastError.contains("timeout") || snap.lastError.contains("deadline exceeded"))]
                if let data = try? JSONSerialization.data(withJSONObject: summary) {
                    try? data.write(to: url, options: .atomic)
                }
            } else if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        #endif
        loggedIn = snap.loggedIn
        if !snap.email.isEmpty { email = snap.email }
        nodeId = snap.nodeId
        wsConnected = snap.wsConnected
        heartbeatOk = snap.heartbeatOk
        lastHeartbeatAt = snap.lastHeartbeatAt
        observedIp = snap.observedIp
        bundleRevision = snap.bundleRevision
        if !snap.lastError.isEmpty {
            lastError = snap.lastError
        } else if !tunnelError {
            lastError = ""
        }
        if !snap.nodeId.isEmpty { readNodeNameFromBundle(snap.nodeId) }
        refreshedConfState()
    }

    private func refreshFromAgentLight() async {
        if agentRefreshInFlight { return }
        agentRefreshInFlight = true
        defer { agentRefreshInFlight = false }
        await refreshFromAgent()
    }

    private func refreshedConfState() {
        let dir = effectiveConfDir()
        hasConf = FileManager.default.fileExists(atPath: dir.appendingPathComponent("node.conf").path)
        let configuredDns = readConfiguredDnsText(dir)
        if configuredDns != customDns {
            customDns = configuredDns
            UserDefaults.standard.set(configuredDns, forKey: "custom_dns")
        }
    }

    private func probeSettings(_ state: AgentStateSnapshot) -> ProbeSettings? {
        guard state.started, state.loggedIn else { return nil }
        return ProbeSettings(home: AppGroupPaths.homeURL, node: state.nodeId, conf: state.confDir)
    }

    func setProbeEnabled(_ enabled: Bool) {
        guard !running, !reconnecting, tunnel.vpnStatus == .disconnected else {
            showToast("请先断开隧道再调整智能组网")
            return
        }
        let current = AgentBridge.getState()
        guard current.generation == agentState.generation, current.nodeId == nodeId,
              current.tenantId == agentState.tenantId, let settings = probeSettings(current) else {
            showToast("请先登录并确认当前节点配置")
            return
        }
        do {
            try settings.setEnabled(enabled)
            probeEnabled = settings.enabled
            showToast(enabled ? "下次连接时启用，未获授权时暂停探测" : "下次连接时使用默认探测")
        } catch {
            showToast("智能组网设置保存失败")
        }
    }

    private func effectiveConfDir() -> URL {
        AgentBridge.effectiveConfDir(agentConfDir: agentState.confDir)
    }

    private func loadCustomDomainFiles() {
        let dir = AppGroupPaths.localConfDirURL
        let proxyFile = dir.appendingPathComponent("custom_proxy_domains.txt")
        let directFile = dir.appendingPathComponent("custom_direct_domains.txt")
        if let s = try? String(contentsOf: proxyFile, encoding: .utf8) {
            customProxyDomains = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let s = try? String(contentsOf: directFile, encoding: .utf8) {
            customDirectDomains = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func syncTunnelState() {
        let vpnStatus = tunnel.vpnStatus
        let status = GnbStatusStore.readStatus()
        let connected = vpnStatus == .connected
        let nowRunning = connected && (status?.running ?? false)
        let waiting = nowRunning && status?.waitingForReply == true
        if waitingForReply != waiting { waitingForReply = waiting }
        // NE may finish reasserting one status sample before the new core is published.
        let now = ProcessInfo.processInfo.systemUptime
        if connected && !nowRunning && (wasRunning || reconnecting) && !tunnelError {
            waitingForCoreSince = waitingForCoreSince ?? now
        } else {
            waitingForCoreSince = nil
        }
        let connecting = vpnStatus == .connecting || vpnStatus == .reasserting ||
            waitingForCoreSince.map { now - $0 < 6 } == true

        if connecting {
            reconnecting = true
        } else if connected && nowRunning {
            reconnecting = false
            tunnelError = false
        } else if vpnStatus == .disconnected {
            reconnecting = false
            if !nowRunning && !lastError.isEmpty && tunnelError {
                // keep failure message
            }
        }

        if nowRunning, let s = status {
            if !wasRunning {
                lastConnectedBundleRev = bundleRevision
                lastTickRx = s.rxBytes ?? 0
                lastTickTx = s.txBytes ?? 0
                lastSampleAt = Date().timeIntervalSince1970
            }
            let sameNode = s.uuid.map { String($0) == nodeId } == true
            activeRouteMode = sameNode ? s.mode.flatMap(GnbRouteMode.init(rawValue:)) : nil
            defaultExits = sameNode ? s.defaultExits ?? [] : []
            activeExitClient = sameNode && activeRouteMode != nil && s.proxyEnabled != nil
                ? (s.proxyEnabled == true ? s.proxyClient : false) : nil
            running = true
            virtualIp = (s.ip4?.isEmpty == false) ? (s.ip4 ?? "") : virtualIp
            if let st = s.startedAt, st > 0 {
                let date = Date(timeIntervalSince1970: TimeInterval(st))
                if connectedSince == nil { connectedSince = date }
            } else if connectedSince == nil {
                connectedSince = Date()
            }
            totalRx = s.rxBytes ?? 0
            totalTx = s.txBytes ?? 0
            let current = GnbStatusStore.readPeers()
            if sameNode, let start = s.startedAt {
                updateRates(current, session: "\(nodeId)/\(start)")
            } else {
                rateSample = nil
                peerRates = [:]
            }
            peers = current
            #if LAN2_DIAGNOSTICS
            if sameNode { recordLAN2(current) }
            #endif
            if activeExitClient == true, activeRouteMode != .rule, let peer = exitPeer {
                receivedFromExit = exitReception.sample(peer: peer.id, bytes: peer.rx,
                                                        now: ProcessInfo.processInfo.systemUptime)
            } else {
                clearExitReception()
            }
        } else {
            clearExitReception()
            rateSample = nil
            peerRates = [:]
            running = false
            defaultExits = []
            activeExitClient = nil
            activeRouteMode = nil
            if vpnStatus == .disconnected || vpnStatus == .invalid {
                let statusErr = GnbStatusStore.readLastError()
                if !statusErr.isEmpty {
                    tunnelError = true
                    lastError = statusErr
                }
                peers = []
                speedText = "0 B/s"
                totalRx = 0
                totalTx = 0
                virtualIp = ""
                connectedSince = nil
                lastTickRx = 0
                lastTickTx = 0
                lastSampleAt = 0
                if wasRunning {
                    reconnecting = false
                }
            }
        }
        wasRunning = running
        if !running && !connecting {
            reconnecting = false
        }
    }

    // MARK: - Basic helpers

    func showToast(_ msg: String) {
        toastWork?.cancel()
        withAnimation { toastText = msg }
        let work = DispatchWorkItem { [weak self] in
            withAnimation { self?.toastText = nil }
        }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }

    func copyToClipboard(_ text: String, label: String = "") {
        UIPasteboard.general.string = text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast("没有可复制的内容")
            return
        }
        if label.isEmpty {
            let preview = trimmed.count > 40 ? String(trimmed.prefix(40)) + "…" : trimmed
            showToast("已复制 \(preview)")
        } else {
            showToast("已复制\(label)")
        }
    }

    #if LAN2_DIAGNOSTICS
    // Private build only. Record classifications, never names or physical addresses.
    private var lastLAN2Snapshot: Data?
    private func recordLAN2(_ rows: [PeerInfo]) {
        let profiles = Dictionary(cloudNodesCache.map { ($0.nodeId, $0) }, uniquingKeysWith: { _, b in b })
        let summary: [[String: Any]] = rows.map { row in
            let profile = profiles[row.id]
            let icon = DeviceKind.resolve(platform: profile?.platform ?? "",
                hints: (profile?.hardware ?? "") + " " + (profile?.name ?? displayNodeName(row.id)))
            return ["tail": Int(row.ip.split(separator: ".").last ?? "") ?? -1,
                    "profile": profile != nil, "hardware": profile?.hardware.contains(where: { !$0.isWhitespace }) == true,
                    "asset": icon.asset, "color": profile?.managementOnline == true,
                    "proxyReady": row.proxyReady, "rx": row.rx, "tx": row.tx, "path": row.pathBadgeCode, "evidence": row.lanEvidence, "gateway": row.lanGatewayStatus]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]),
              data != lastLAN2Snapshot,
              let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        do {
            try data.write(to: dir.appendingPathComponent("LAN2Diagnostics.json"), options: [.atomic, .completeFileProtection])
            lastLAN2Snapshot = data
        } catch { return }
    }
    #endif

    func displayNodeName(_ id: String) -> String {
        if id.isEmpty { return "" }
        return nodeNames[id] ?? id
    }

    func saveNodeName(_ id: String, _ name: String) {
        guard !id.isEmpty, !name.isEmpty, name != id else { return }
        nodeNames[id] = name
        UserDefaults.standard.set(name, forKey: "node_name_\(id)")
    }

    func refreshNow() {
        Task {
            await refreshFromAgent()
            await refreshProxyPolicy()
            let gwRes = await LocalApiClient.getGateway()
            if gwRes.ok, let host = gwRes.data?["host"] as? String, !host.isEmpty {
                gatewayHost = host
            }
            let z = await fetchZoneLabel()
            if !z.isEmpty { zoneLabel = z }
        }
    }

    // MARK: - Tabs & settings

    func selectTab(_ idx: Int) {
        if idx == 2 && activeTab == 2 {
            settingsSubTab = nil
        }
        activeTab = idx
    }

    func switchSettingsSubTab(_ sub: Int) {
        activeTab = 2
        settingsSubTab = sub
    }

    func showSettingsMenu() {
        settingsSubTab = nil
    }

    func settingsTitle(_ sub: Int) -> String {
        let titles = ["帐号配置", "节点配置", "网关配置", "域名加速", "应用分流", "诊断", "日志", "关于"]
        return (sub >= 0 && sub < titles.count) ? titles[sub] : "设置"
    }

    // MARK: - Derived display state

    var hasBundleUpdate: Bool {
        running && lastConnectedBundleRev > 0 && bundleRevision > lastConnectedBundleRev
    }

    var effectiveCustomDns: String {
        let s = customDns.trimmingCharacters(in: .whitespaces)
        switch selectedMode {
        case .rule: return s.isEmpty ? "跟随当前网络" : s
        case .bypassLan: return "国内直连 · 海外 \(s.isEmpty ? "1.1.1.1" : s)"
        case .global: return s.isEmpty ? "1.1.1.1, 8.8.8.8" : s
        }
    }

    func cleanDnsStatusText() -> String {
        effectiveCustomDns
    }

    private var availableTier: [StartupExit] {
        guard running, activeExitClient == true, defaultExits.count > 1,
              defaultExits.contains(where: { String($0.id) == proxyExitId }) else { return [] }
        return StartupExit.preferred(defaultExits) { id in
            peers.contains { $0.id == String(id) && $0.proxyReady }
        }
    }

    private var displayedExitId: String {
        availableTier.first.map { String($0.id) } ?? proxyExitId
    }

    var currentExitName: String { displayNodeName(displayedExitId) }

    var exitPeer: PeerInfo? {
        guard running, !proxyExitId.isEmpty else { return nil }
        let id = displayedExitId
        return peers.first { $0.id == id }
    }

    private func clearExitReception() {
        exitReception = ExitReception()
        if receivedFromExit { receivedFromExit = false }
    }

    var exitLinkState: ExitLinkState {
        ExitLinkState.resolve(running: running, localOnly: (activeRouteMode ?? selectedMode) == .rule,
                              selected: !proxyExitId.isEmpty, client: activeExitClient,
                              online: exitPeer?.online == true, received: receivedFromExit, uptime: uptimeSeconds)
    }

    var currentProxyExitWanIp: String {
        exitLinkState == .reachable ? (exitPeer?.wanIp ?? "") : ""
    }

    var proxyExitStatusText: String {
        if proxyExitId.isEmpty { return "未开启（直连）" }
        if (activeRouteMode ?? selectedMode) == .rule || exitLinkState == .inactive {
            return "\(currentExitName)（未启用）"
        }
        if !availableTier.isEmpty {
            let address = exitPeer?.ip ?? ""
            let label = availableTier.count > 1 ? "同优先级候选" : "优先可用"
            return "\(label) · \(currentExitName)" + (address.isEmpty ? "" : " (\(address))")
        }
        let vipPart = proxyExitVia.isEmpty ? "" : " (\(proxyExitVia))"
        return "\(currentExitName)\(vipPart)"
    }

    var proxyExitStatusColor: Color {
        proxyExitId.isEmpty ? Palette.textSecondary : Palette.textPrimary
    }

    var networkQuality: (text: String, color: Color) {
        switch exitLinkState {
        case .disconnected: return ("未连接", Palette.textSecondary)
        case .localOnly: return ("仅内网模式", Palette.textSecondary)
        case .disabled: return ("直连模式", Palette.textSecondary)
        case .inactive: return ("出口未启用", Palette.textSecondary)
        case .unknown: return ("出口状态未知", Palette.textSecondary)
        case .receiving: return ("出口已有回包", Palette.greenDark)
        case .connecting: return ("出口探测中…", Palette.textSecondary)
        case .unconfirmed: return ("尚未确认出口链路", Color(hex: "#B45309"))
        case .reachable: break
        }
        guard let p = exitPeer else { return ("出口状态未知", Palette.textSecondary) }
        if p.transport == "utc_tcp" && p.online { return (p.linkLabel, Palette.blueDark) }
        if p.direct {
            return (p.latencyMs > 0 ? "直连 · \(p.latencyMs)ms" : "直连", Palette.greenDark)
        }
        return (p.linkLabel, Palette.blueDark)
    }

    var metaDomesticLabel: String {
        if selectedMode == .rule { return "出口 IP" }
        return region == "international" ? "直连 IP" : "国内 IP"
    }

    func metaProxyIpText() -> (text: String, color: Color) {
        switch exitLinkState {
        case .disabled, .inactive, .localOnly: return ("未启用", Palette.textMuted)
        case .disconnected: return ("未连接", Palette.textMuted)
        case .connecting, .unconfirmed, .unknown, .receiving: return networkQuality
        case .reachable:
            let wan = currentProxyExitWanIp
            return (wan.isEmpty ? "地址未知 (\(currentExitName))" : "\(wan) (\(currentExitName))", Palette.textPrimary)
        }
    }

    var heartbeatText: String {
        if heartbeatOk && lastHeartbeatAt > 0 {
            let ago = max(0, Int(Date().timeIntervalSince1970 - lastHeartbeatAt))
            return "正常 · \(ago)s 前"
        }
        if !nodeId.isEmpty { return "待上报" }
        if !agentState.lastError.isEmpty { return "失败" }
        return "—"
    }

    var uptimeSeconds: Int {
        guard running, let since = connectedSince else { return 0 }
        return max(0, Int(Date().timeIntervalSince(since)))
    }

    var heartbeatPillText: String { heartbeatText }

    var currentExitDisplayInHero: String { proxyExitStatusText }

    // MARK: - Tick & tunnel lifecycle

    func tick() {
        syncTunnelState()
        let now = Date()
        if activeTab == 1 && loggedIn && now.timeIntervalSince(lastCloudFetchAt) >= 60 && !cloudNodesLoading {
            Task { await fetchCloudNodes() }
        }
        if now.timeIntervalSince(lastAgentRefreshAt) >= 2.0 {
            lastAgentRefreshAt = now
            Task { await refreshFromAgentLight() }
        }
        guard running else {
            if speedText != "0 B/s" { speedText = "0 B/s" }
            return
        }
        let nowTs = now.timeIntervalSince1970
        let dt = max(1.0, nowTs - lastSampleAt)
        let delta = Double((totalRx >= lastTickRx ? totalRx - lastTickRx : 0) + (totalTx >= lastTickTx ? totalTx - lastTickTx : 0))
        speedText = "\(fmtBytes(Int64(delta / dt)))/s"
        lastTickRx = totalRx
        lastTickTx = totalTx
        lastSampleAt = nowTs
    }

    func toggleConnection() {
        if running || reconnecting {
            stopTunnel()
        } else {
            guard hasConf else {
                showToast("请先绑定设备后再连接")
                sheet = .deviceSwitcher
                return
            }
            startTunnel()
        }
    }

    func startTunnel() {
        tunnelError = false
        lastError = ""
        reconnecting = true
        Task {
            _ = await ensureAgentStarted()
            await refreshFromAgent()
            guard hasConf else {
                reconnecting = false
                showToast("请先绑定设备后再连接")
                sheet = .deviceSwitcher
                return
            }
            let dir = effectiveConfDir()
            do {
                _ = try GnbConfigParser.parseAndValidate(confDir: dir, modeOverride: selectedMode)
            } catch {
                reconnecting = false
                tunnelError = true
                lastError = error.localizedDescription
                showToast("配置无效: \(error.localizedDescription)")
                return
            }
            writeRouteModeToConf(selectedMode)
            let gw = agentState.gateway.isEmpty ? AgentBridge.defaultGateway : agentState.gateway
            do {
                try await tunnel.start(mode: selectedMode, confDir: dir, gateway: gw)
            } catch {
                reconnecting = false
                tunnelError = true
                lastError = error.localizedDescription
                showToast("连接失败: \(error.localizedDescription)")
            }
        }
    }

    func stopTunnel() {
        clearExitReception()
        reconnecting = false
        running = false
        wasRunning = false
        connectedSince = nil
        peers = []
        speedText = "0 B/s"
        lastTickRx = 0
        lastTickTx = 0
        lastSampleAt = 0
        totalRx = 0
        totalTx = 0
        virtualIp = ""
        tunnelError = false
        tunnel.stop()
    }

    func reconnectIfRunning() {
        guard running || reconnecting else { return }
        Task {
            tunnel.stop()
            reconnecting = true
            try? await Task.sleep(nanoseconds: 700_000_000)
            startTunnel()
        }
    }

    // MARK: - Route / DNS / proxy policy

    private func vpnConfURL(_ dir: URL) -> URL {
        dir.appendingPathComponent("ios_vpn.conf")
    }

    private func readNonEmptyConfLines(_ file: URL) -> [String] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private func writeCleanDnsToConf(_ dnsValue: String) {
        let dir = effectiveConfDir()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = vpnConfURL(dir)
        let existing = readNonEmptyConfLines(file)
        var kept = existing.filter { line in
            let trimmed = line.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespaces) ?? ""
            return !trimmed.lowercased().hasPrefix("dns=")
        }
        let hasMode = kept.contains { line in
            let trimmed = line.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespaces) ?? ""
            return trimmed.lowercased().hasPrefix("mode=")
        }
        if !hasMode { kept.insert("mode=\(selectedMode.rawValue)", at: 0) }
        let cleaned = dnsValue.trimmingCharacters(in: .whitespaces)
        if !cleaned.isEmpty { kept.append("dns=\(cleaned)") }
        try? (kept.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        customDns = cleaned
        UserDefaults.standard.set(cleaned, forKey: "custom_dns")
    }

    private func writeRouteModeToConf(_ mode: GnbRouteMode) {
        let dir = effectiveConfDir()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = vpnConfURL(dir)
        let existing = readNonEmptyConfLines(file)
        var kept = existing.filter { line in
            let trimmed = line.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespaces) ?? ""
            return !trimmed.lowercased().hasPrefix("mode=")
        }
        kept.insert("mode=\(mode.rawValue)", at: 0)
        try? (kept.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    private func readConfiguredDnsText(_ dir: URL) -> String {
        for name in GnbConfigParser.vpnConfNames {
            let file = dir.appendingPathComponent(name)
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for raw in text.components(separatedBy: .newlines) {
                let trimmed = raw.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespaces) ?? ""
                if trimmed.lowercased().hasPrefix("dns=") {
                    return String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return ""
    }

    func applyRouteMode(_ mode: GnbRouteMode) {
        selectedMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "route_mode")
        writeRouteModeToConf(mode)
        if running || reconnecting {
            showToast("已切换为「\(mode.title)」，正在重连")
            reconnectIfRunning()
        } else {
            showToast("已设为「\(mode.title)」")
        }
    }

    struct ExitGrant {
        let allowed: Bool
        let name: String
        let reason: String
    }

    var exitIdentity: String { [gatewayHost, agentState.tenantId, email, nodeId, String(loggedIn), String(agentState.generation)].joined(separator: "|") }

    func exitGrants() async -> [String: ExitGrant]? {
        let identity = exitIdentity
        guard loggedIn, UInt64(nodeId) != nil else { return nil }
        let response = await LocalApiClient.accelerationExits(nodeId)
        guard identity == exitIdentity, response.ok,
              let capability = response.data?["capability"] as? [String: Any],
              capability["effective_enabled"] as? Bool == true,
              let devices = response.data?["devices"] as? [[String: Any]] else { return nil }
        var grants: [String: ExitGrant] = [:]
        for d in devices {
            guard let id = d["node_id"] as? String, id != nodeId else { continue }
            grants[id] = ExitGrant(allowed: d["selectable"] as? Bool == true && d["bound"] as? Bool != false,
                                  name: d["node_name"] as? String ?? id,
                                  reason: d["unavailable_reason"] as? String ?? "当前链路不可用")
        }
        for d in response.data?["excluded"] as? [[String: Any]] ?? [] {
            guard let id = d["node_id"] as? String, grants[id] == nil, id != nodeId else { continue }
            grants[id] = ExitGrant(allowed: false, name: d["node_name"] as? String ?? id,
                                   reason: d["reason"] as? String ?? "不可用")
        }
        return grants
    }

    func applyProxyExit(enable: Bool, nodeId: String?, vip: String?) {
        let targetId = enable ? (nodeId ?? "") : ""
        let targetVia = enable ? (vip ?? "") : ""
        let identity = exitIdentity
        Task { [self] in
            _ = await ensureAgentStarted()
            if enable && loggedIn {
                guard let grants = await exitGrants(), grants[targetId]?.allowed == true else {
                    showToast("无法确认出口权限，请重新选择")
                    return
                }
            }
            guard identity == exitIdentity else { return }
            let res = await LocalApiClient.setProxyPolicy(
                enabled: enable && !targetId.isEmpty,
                exitNodeId: targetId.isEmpty ? nil : targetId,
                exitVia: targetVia.isEmpty ? nil : targetVia,
                region: region,
                consumer: loggedIn ? self.nodeId : nil
            )
            guard identity == exitIdentity else { return }
            if res.ok {
                proxyExitId = enable && !targetId.isEmpty ? targetId : ""
                proxyExitVia = enable && !targetId.isEmpty ? targetVia : ""
                UserDefaults.standard.set(proxyExitId, forKey: "proxy_exit_id")
                UserDefaults.standard.set(proxyExitVia, forKey: "proxy_exit_via")
                if !proxyExitId.isEmpty {
                    showToast("代理出口已切换为 \(displayNodeName(proxyExitId))")
                    if running && selectedMode == .rule {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                            self?.showToast("提示：当前为「仅内网」模式，如需公网走出口请切换「智能分流」或「全局模式」")
                        }
                    }
                } else {
                    showToast("已关闭代理出口（直连）")
                }
                if running || reconnecting { reconnectIfRunning() }
            } else {
                showToast("设置代理出口失败: \(formatApiError(res.message))")
            }
        }
    }

    @discardableResult
    func applyCleanDns(_ value: String, label: String) -> Bool {
        let cleaned = value.trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty {
            writeCleanDnsToConf("")
        } else {
            let tokens = cleaned.split(whereSeparator: { $0 == "," || $0 == " " }).map { String($0) }
            let bad = tokens.filter { !isValidIPv4($0) }
            if !bad.isEmpty {
                showToast("DNS 格式无效: \(bad.joined(separator: ", "))")
                return false
            }
            writeCleanDnsToConf(tokens.joined(separator: ", "))
        }
        if running || reconnecting {
            showToast("已切换 DNS 为「\(label)」，正在重连生效")
            reconnectIfRunning()
        } else {
            showToast("已保存 DNS「\(label)」")
        }
        return true
    }

    func saveDnsAndApps(dns: String, mode: AppProxyMode, apps: Set<String>) {
        let trimmed = dns.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            writeCleanDnsToConf("")
        } else {
            let tokens = trimmed.split(whereSeparator: { $0 == "," || $0 == " " }).map { String($0) }
            let bad = tokens.filter { !isValidIPv4($0) }
            if !bad.isEmpty {
                showToast("DNS 格式无效: \(bad.joined(separator: ", "))")
                return
            }
            writeCleanDnsToConf(tokens.joined(separator: ", "))
        }
        appProxyMode = mode
        selectedApps = apps
        UserDefaults.standard.set(mode.rawValue, forKey: "app_proxy_mode")
        UserDefaults.standard.set(Array(apps), forKey: "selected_apps")
        if mode == .allow && apps.isEmpty { showToast("「仅选中应用」尚未选择应用，将对全部应用生效") }
        if mode == .deny && apps.isEmpty { showToast("「排除选中应用」尚未选中应用，将对全部应用生效") }
        if mode != .all {
            showToast("已保存 DNS 设置；iOS 系统不支持按应用分流，策略将作用于全部流量")
        } else {
            showToast("策略已保存，重连后生效")
        }
    }

    @discardableResult
    func saveCustomDomains(proxyText: String, directText: String) -> Bool {
        let proxyResult = normalizeDomainRules(proxyText)
        let directResult = normalizeDomainRules(directText)
        let invalid = proxyResult.invalid + directResult.invalid
        if !invalid.isEmpty {
            let shown = invalid.prefix(3).joined(separator: ", ")
            let suffix = invalid.count > 3 ? " 等 \(invalid.count) 条" : ""
            showToast("域名格式无效: \(shown)\(suffix)")
            return false
        }
        customProxyDomains = proxyResult.text
        customDirectDomains = directResult.text
        UserDefaults.standard.set(customProxyDomains, forKey: "custom_proxy_domains")
        UserDefaults.standard.set(customDirectDomains, forKey: "custom_direct_domains")
        let proxySnapshot = customProxyDomains
        let directSnapshot = customDirectDomains
        Task {
            try? AppGroupPaths.ensureDirectoriesExist()
            let dir = AppGroupPaths.localConfDirURL
            try? (proxySnapshot.isEmpty ? "" : proxySnapshot + "\n").write(to: dir.appendingPathComponent("custom_proxy_domains.txt"), atomically: true, encoding: .utf8)
            try? (directSnapshot.isEmpty ? "" : directSnapshot + "\n").write(to: dir.appendingPathComponent("custom_direct_domains.txt"), atomically: true, encoding: .utf8)
            var resp = await Task.detached { AgentBridge.dnsReload() }.value
            if running, let ext = await tunnel.reloadDns(), !ext.isEmpty {
                resp = ext
            }
            let cp = (resp["custom_proxy"] as? NSNumber)?.intValue ?? 0
            let cd = (resp["custom_direct"] as? NSNumber)?.intValue ?? 0
            let bl = (resp["baseline"] as? NSNumber)?.intValue ?? 0
            showToast("域名规则已热生效：出口 \(cp) 条 / 直连 \(cd) 条 / 基线 \(bl) 条")
        }
        return true
    }

    private func normalizeDomainRules(_ raw: String) -> (text: String, invalid: [String]) {
        var out: [String] = []
        var invalid: [String] = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if line.isEmpty { continue }
            var d = line.lowercased()
            if d.hasPrefix("*.") { d = String(d.dropFirst(2)) }
            if d.hasPrefix(".") { d = String(d.dropFirst()) }
            if d.hasSuffix(".") { d = String(d.dropLast()) }
            guard isValidDomainName(d) else {
                invalid.append(line)
                continue
            }
            if !out.contains(d) { out.append(d) }
        }
        return (out.joined(separator: "\n"), invalid)
    }

    private func isValidDomainName(_ d: String) -> Bool {
        if d.isEmpty || d.count > 253 { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        let labels = d.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            if label.isEmpty || label.count > 63 { return false }
            if label.hasPrefix("-") || label.hasSuffix("-") { return false }
            if label.unicodeScalars.contains(where: { !allowed.contains($0) }) { return false }
        }
        return true
    }

    func refreshCloudDomains() {
        showToast("正在从 ctl.mynet.club 拉取最新域名库…")
        Task {
            var resp = await Task.detached { AgentBridge.dnsRefreshBaseline() }.value
            if running, let ext = await tunnel.refreshCloudDns(), !ext.isEmpty {
                resp = ext
            }
            if (resp["ok"] as? Bool) == true {
                let n = (resp["baseline"] as? NSNumber)?.intValue ?? 0
                showToast("云端域名库已更新，共 \(n) 条")
            } else {
                showToast("刷新失败: \(formatApiError((resp["error"] as? String) ?? "未知错误"))")
            }
        }
    }

    func isValidIPv4(_ s: String) -> Bool {
        GnbIPv4.isValid(s)
    }

    // MARK: - Account actions

    func runLogin(email rawEmail: String, password: String) {
        let e = rawEmail.trimmingCharacters(in: .whitespaces)
        if e.isEmpty || password.isEmpty {
            showToast("请填写邮箱和密码")
            return
        }
        authResult = "正在登录..."
        Task {
            _ = await ensureAgentStarted()
            let res = await LocalApiClient.login(email: e, password: password)
            if res.ok {
                let loggedEmail = (res.data?["user_email"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? e
                authResult = "✓ 登录成功: \(loggedEmail)"
                showToast("登录成功")
                await prefetchNodeNames()
                await refreshFromAgent()
            } else {
                let friendly = formatApiError(res.message)
                let hint = (friendly.contains("租户") || friendly.contains("网络区"))
                    ? "\n提示：请点击上方「修改」将网关切换为你的专属网络区域名（如 <slug>.mynet.club）。"
                    : ""
                authResult = "✗ 登录失败: \(friendly)\(hint)"
            }
        }
    }

    func runLogout() {
        Task {
            _ = await ensureAgentStarted()
            let res = await LocalApiClient.logout()
            authResult = res.ok ? "已退出登录" : "退出提示: \(formatApiError(res.message))"
            await refreshFromAgent()
        }
    }

    // MARK: - Claim / device actions

    func runClaimToken(raw: String, rebuildKeys: Bool = false) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            showToast("请先扫码或粘贴配对码")
            return
        }
        if rebuildKeys {
            startClaimToken(raw: trimmed, rebuildKeys: true)
            return
        }
        tokenResult = "正在检查本机是否已有该设备..."
        Task { [self] in
            _ = await ensureAgentStarted()
            let probe = await Task.detached { AgentBridge.claimProbe(trimmed) }.value
            if (probe["has_local_key"] as? Bool) == true {
                let nid = (probe["node_id"] as? String) ?? ""
                let keyPath = (probe["key_path"] as? String) ?? ""
                tokenResult = "该设备已在本机绑定过，等待你确认是否重建密钥"
                confirmRebuildKeys(nodeId: nid, keyPath: keyPath) { [weak self] in
                    self?.startClaimToken(raw: trimmed, rebuildKeys: true)
                }
            } else {
                startClaimToken(raw: trimmed, rebuildKeys: false)
            }
        }
    }

    private func confirmRebuildKeys(nodeId nid: String, keyPath: String, onConfirm: @escaping () -> Void) {
        let who = nid.isEmpty ? "该设备" : "设备 \(displayNodeName(nid))"
        var msg = "本机已有该设备的私钥"
        if !keyPath.isEmpty { msg += "：\n\(keyPath)" }
        msg += "\n\n重建密钥会替换旧私钥，旧设备与已同步旧公钥的对端将失联。\n如果只是想重新连接，请取消本对话框，直接去【连接】页点连接。"
        confirm = ConfirmRequest(
            title: "\(who) 已在本机绑定过",
            message: msg,
            confirmTitle: "重建密钥",
            cancelTitle: "取消（保留原密钥）",
            destructive: true,
            onConfirm: onConfirm
        )
    }

    private func startClaimToken(raw: String, rebuildKeys: Bool) {
        tokenResult = rebuildKeys ? "正在按确认重建密钥并绑定..." : "正在本机生成 Ed25519 密钥并向网关绑定..."
        Task { [self] in
            _ = await ensureAgentStarted()
            let resp = await Task.detached { AgentBridge.claimToken(raw, rebuildKeys: rebuildKeys) }.value
            let nid = (resp["node_id"] as? String) ?? ""
            if !nid.isEmpty { readNodeNameFromBundle(nid) }
            if (resp["needs_confirm"] as? Bool) == true && !rebuildKeys {
                tokenResult = "该设备已在本机绑定过，等待你确认是否重建密钥"
                confirmRebuildKeys(nodeId: nid, keyPath: "") { [weak self] in
                    self?.startClaimToken(raw: raw, rebuildKeys: true)
                }
            } else if (resp["ok"] as? Bool) == true {
                await refreshFromAgent()
                let shown = nid.isEmpty ? nodeId : nid
                tokenResult = "✓ 绑定成功（设备 \(displayNodeName(shown))），正在跳转连接页..."
                showToast(rebuildKeys ? "已重建密钥并绑定" : "设备绑定完成")
                activeTab = 0
                if running || reconnecting { reconnectIfRunning() }
            } else {
                tokenResult = "✗ 绑定失败: \(formatApiError((resp["error"] as? String) ?? "未知错误"))"
            }
        }
    }

    private func readNodeNameFromBundle(_ id: String) {
        guard !id.isEmpty else { return }
        let file = AppGroupPaths.homeURL.appendingPathComponent("var/bundle.json")
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let nodeObj = obj["node"] as? [String: Any]
        let candidates: [String] = [
            (obj["node_name"] as? String) ?? "",
            (nodeObj?["node_name"] as? String) ?? "",
            (nodeObj?["name"] as? String) ?? "",
            (obj["name"] as? String) ?? "",
        ]
        if let name = candidates.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            saveNodeName(id, name.trimmingCharacters(in: .whitespaces))
        }
    }

    private func prefetchNodeNames() async {
        var ids: [String] = []
        if !nodeId.isEmpty { ids.append(nodeId) }
        var names = await LocalApiClient.getPeerNames(ids: ids)
        if names.isEmpty { names = await LocalApiClient.getPeerNames(ids: []) }
        if !names.isEmpty {
            for (id, nm) in names { saveNodeName(id, nm) }
            if !cloudNodesCache.isEmpty { return }
        }
        let generation = agentState.generation
        let observer = nodeId
        let res = await LocalApiClient.getCloudNodes()
        guard generation == agentState.generation, observer == nodeId else { return }
        if res.ok, let raw = res.raw {
            let items = parseCloudNodes(raw)
            for n in items { saveNodeName(n.nodeId, n.name) }
            if !items.isEmpty { cloudNodesCache = items }
        }
    }

    struct ExitCandidate: Identifiable {
        let peer: PeerInfo
        let recommended: Bool
        var id: String { peer.id }
        var online: Bool { peer.online }
    }

    private func parseRouteConfCandidates(_ dir: URL) -> (gatewayIds: Set<String>, peers: [PeerInfo]) {
        let routeConf = dir.appendingPathComponent("route.conf")
        guard let text = try? String(contentsOf: routeConf, encoding: .utf8) else { return ([], []) }
        var gateways = Set<String>()
        var out: [PeerInfo] = []
        var seen = Set<String>()
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespaces) ?? ""
            if line.isEmpty { continue }
            let sep: Character = line.contains("|") ? "|" : "/"
            let fields = line.split(separator: sep).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 2 else { continue }
            let id = fields[0]
            let vip = fields[1]
            if vip == "0.0.0.0" && !id.isEmpty { gateways.insert(id) }
            if !id.isEmpty && id != nodeId && !vip.isEmpty && vip != "0.0.0.0" && !vip.hasSuffix(".0") && seen.insert(id).inserted {
                out.append(PeerInfo(id: id, ip: vip, wanIp: "", direct: false, latencyMs: 0, rx: 0, tx: 0, lastSeen: 0))
            }
        }
        return (gateways, out)
    }

    func exitCandidates() -> (usable: [ExitCandidate], offline: [ExitCandidate]) {
        let dir = effectiveConfDir()
        let routeInfo = parseRouteConfCandidates(dir)
        gatewayPeerIds = routeInfo.gatewayIds
        var candidates: [ExitCandidate] = []
        var seen = Set<String>()
        if running {
            for p in peers {
                let id = p.id.trimmingCharacters(in: .whitespaces)
                let vip = p.ip.trimmingCharacters(in: .whitespaces)
                if id.isEmpty || id == nodeId || vip.isEmpty || vip.hasSuffix(".0") || !seen.insert(id).inserted { continue }
                candidates.append(ExitCandidate(peer: p, recommended: gatewayPeerIds.contains(id)))
            }
        }
        if candidates.isEmpty {
            for p in routeInfo.peers {
                if seen.insert(p.id).inserted {
                    candidates.append(ExitCandidate(peer: p, recommended: gatewayPeerIds.contains(p.id)))
                }
            }
        }
        let usable: [ExitCandidate]
        let offline: [ExitCandidate]
        if running {
            usable = candidates.filter { $0.peer.online }.sorted { a, b in
                if a.recommended != b.recommended { return a.recommended && !b.recommended }
                if a.peer.direct != b.peer.direct { return a.peer.direct && !b.peer.direct }
                let la = a.peer.latencyMs > 0 ? a.peer.latencyMs : Int.max
                let lb = b.peer.latencyMs > 0 ? b.peer.latencyMs : Int.max
                return la < lb
            }
            offline = candidates.filter { !$0.peer.online }
        } else {
            usable = candidates.sorted { a, b in
                if a.recommended != b.recommended { return a.recommended && !b.recommended }
                return a.peer.id < b.peer.id
            }
            offline = []
        }
        return (usable, offline)
    }

    // MARK: - Cloud nodes

    private func normalizeIp(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.isEmpty || s.lowercased() == "null" { return "" }
        if s.contains(".") { return s }
        if let v = Int64(s), v > 0, v <= 0xFFFFFFFF {
            return "\((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)"
        }
        return s
    }

    private func parseNodeStatusCode(_ raw: Any?) -> Int {
        if let n = raw as? NSNumber { return n.intValue }
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), !s.isEmpty else { return -1 }
        if let n = Int(s) { return n }
        switch s {
        case "unconfigured", "pending", "new": return -1
        case "disabled", "inactive": return 0
        case "enabled", "offline": return 1
        case "online", "active": return 2
        case "maintenance": return 99
        default: return 1
        }
    }

    private func extractNodeArray(_ obj: [String: Any]) -> [[String: Any]]? {
        if let arr = obj["data"] as? [[String: Any]] { return arr }
        if let dataObj = obj["data"] as? [String: Any] {
            for key in ["nodes", "items", "list", "data"] {
                if let arr = dataObj[key] as? [[String: Any]] { return arr }
            }
        }
        for key in ["nodes", "items", "list"] {
            if let arr = obj[key] as? [[String: Any]] { return arr }
        }
        return nil
    }

    private func parseCloudNodes(_ raw: [String: Any]) -> [CloudNodeItem] {
        guard let arr = extractNodeArray(raw) else { return [] }
        var result: [CloudNodeItem] = []
        for item in arr {
            func str(_ keys: [String]) -> String {
                for k in keys {
                    if let v = item[k] as? String, !v.isEmpty { return v }
                    if let n = item[k] as? NSNumber { return n.stringValue }
                }
                return ""
            }
            let nid = str(["node_id", "id"])
            if nid.isEmpty { continue }
            let name = str(["node_name", "name"]).isEmpty ? nid : str(["node_name", "name"])
            let vip = normalizeIp(str(["node_ip", "virtual_ip", "vpn_ip"]))
            let code = parseNodeStatusCode(item["node_status"] ?? item["status"])
            let label: String
            switch code {
            case -1: label = "未配置"
            case 0: label = "已禁用"
            case 1: label = "已配置(离线)"
            case 2: label = "在线使用中"
            case 99: label = "维护中"
            default: label = "已配置"
            }
            let presence = item["device_presence"] as? [String: Any]
            let stamps = [presence?["last_heartbeat_at"], item["last_heartbeat_ts"],
                          item["last_heartbeat_at"], item["last_seen"]]
            let stamp = stamps.compactMap { value in
                (value as? NSNumber)?.doubleValue ?? Double(value as? String ?? "")
            }.first { $0 > 0 } ?? 0
            let metadata = DeviceKind.metadata(item)
            result.append(CloudNodeItem(
                nodeId: nid,
                name: name,
                virtualIp: vip,
                statusCode: code,
                statusLabel: label,
                isAvailable: code == -1,
                isInUse: code == 1 || code == 2 || code == 99,
                management: presence?["device_status"] as? String ?? str(["device_status"]),
                heartbeat: stamp > 100_000_000_000 ? stamp / 1000 : stamp,
                hardware: metadata.hardware,
                platform: metadata.platform
            ))
        }
        return result
    }

    private func fetchCloudNodes() async {
        if cloudNodesLoading { return }
        cloudNodesLoading = true
        defer { cloudNodesLoading = false }
        _ = await ensureAgentStarted()
        let generation = agentState.generation
        let observer = nodeId
        let res = await LocalApiClient.getCloudNodes()
        guard generation == agentState.generation, observer == nodeId else { return }
        if res.ok, let raw = res.raw {
            let items = parseCloudNodes(raw)
            if !items.isEmpty {
                cloudNodesCache = items
                for n in items { saveNodeName(n.nodeId, n.name) }
            }
        }
        lastCloudFetchAt = Date()
    }

    func cloudNodes() -> [CloudNodeItem] {
        if Date().timeIntervalSince(lastCloudFetchAt) > 5 && !cloudNodesLoading {
            Task { await fetchCloudNodes() }
        }
        return cloudNodesCache
    }

    func claimCloudNode(_ item: CloudNodeItem) {
        Task {
            _ = await ensureAgentStarted()
            showToast("正在切换到 \(item.name) ...")
            let resp = await Task.detached { AgentBridge.claimNode(item.nodeId) }.value
            if (resp["ok"] as? Bool) == true {
                saveNodeName(item.nodeId, item.name)
                readNodeNameFromBundle(item.nodeId)
                showToast("已切换到 \(item.name)")
                await refreshFromAgent()
                if running || reconnecting { reconnectIfRunning() }
                sheet = nil
                activeTab = 0
            } else {
                showToast("切换失败: \(formatApiError((resp["error"] as? String) ?? "未知错误"))")
            }
        }
    }

    // MARK: - Gateway / bundle

    private func fetchZoneLabel() async -> String {
        let zRes = await LocalApiClient.getZoneContext()
        guard let d = zRes.data, (d["resolved"] as? Bool) == true else { return "" }
        let nameRaw = (d["name"] as? String) ?? ""
        let isDefault = (d["is_default_gateway"] as? Bool) ?? false
        let name = nameRaw.isEmpty ? (isDefault ? "默认网络区" : "网络区") : nameRaw
        let host = (d["gateway_host"] as? String) ?? ""
        return host.isEmpty ? name : "\(name)（\(host)）"
    }

    private func refreshProxyPolicy() async {
        let identity = exitIdentity
        let res = await LocalApiClient.getProxyPolicy()
        guard identity == exitIdentity, res.ok else { return }
        guard let eff = res.data?["effective"] as? [String: Any] else {
            proxyExitId = ""
            proxyExitVia = ""
            UserDefaults.standard.set("", forKey: "proxy_exit_id")
            UserDefaults.standard.set("", forKey: "proxy_exit_via")
            return
        }
        let policy = (eff["policy"] as? [String: Any]) ?? eff
        let role = (policy["role"] as? String)?.lowercased()
        let enabled = policy["enabled"] as? Bool == true && (role == nil || role == "client" || role == "both")
        var exitArr = policy["exits"] as? [[String: Any]]
        if exitArr == nil { exitArr = res.data?["plugin_exits"] as? [[String: Any]] }
        var firstId = ""
        var firstVia = ""
        if let exits = exitArr {
            for item in exits {
                if (item["enabled"] as? Bool) ?? true {
                    firstId = (item["node_id"] as? String) ?? ""
                    firstVia = (item["via"] as? String) ?? ""
                    if !firstId.isEmpty { break }
                }
            }
        }
        proxyExitId = enabled ? firstId : ""
        proxyExitVia = enabled ? firstVia : ""
        UserDefaults.standard.set(proxyExitId, forKey: "proxy_exit_id")
        UserDefaults.standard.set(proxyExitVia, forKey: "proxy_exit_via")
    }

    func gatewayValidationError(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "请输入网关域名" }
        if s.rangeOfCharacter(from: .whitespacesAndNewlines) != nil { return "网关地址不能包含空白字符" }
        let candidate = s.contains("://") ? s : "wss://\(s)"
        guard let u = URL(string: candidate),
              let scheme = u.scheme?.lowercased(),
              let host = u.host,
              !host.isEmpty else {
            return "网关地址格式无效，请输入如 gw.mynet.club"
        }
        guard ["http", "https", "ws", "wss"].contains(scheme) else {
            return "仅支持 wss/https/ws/http 网关地址"
        }
        if u.user != nil || u.password != nil { return "网关地址不能包含账号信息" }
        if u.query != nil || u.fragment != nil { return "网关地址不能包含查询参数" }
        if host.count > 253 { return "网关域名过长" }
        let lowerHost = host.lowercased()
        if GnbIPv4.isValid(host) || lowerHost == "localhost" {
            // IPv4 / localhost are valid hosts
        } else {
            let labels = lowerHost.split(separator: ".", omittingEmptySubsequences: false)
            if labels.count < 2 { return "请输入完整网关域名，如 gw.mynet.club" }
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
            for label in labels {
                if label.isEmpty || label.count > 63 { return "网关域名格式无效" }
                if label.hasPrefix("-") || label.hasSuffix("-") { return "网关域名格式无效" }
                if label.unicodeScalars.contains(where: { !allowed.contains($0) }) { return "网关域名格式无效" }
            }
            if labels.last?.contains(where: { $0.isLetter }) != true { return "网关域名格式无效" }
        }
        if let port = u.port, port < 1 || port > 65535 { return "网关端口无效" }
        return nil
    }

    func runSaveGateway(_ raw: String) {
        let gw = raw.trimmingCharacters(in: .whitespaces)
        if let err = gatewayValidationError(gw) {
            gatewayStatus = "✗ \(err)"
            gatewayStatusIsError = true
            showToast(err)
            return
        }
        gatewayStatus = "正在切换网关..."
        gatewayStatusIsError = false
        Task {
            _ = await ensureAgentStarted()
            let res = await LocalApiClient.setGateway(gw)
            if res.ok {
                let bridgeResp = await Task.detached { AgentBridge.setGateway(gw) }.value
                guard (bridgeResp["ok"] as? Bool) == true else {
                    let msg = formatApiError((bridgeResp["error"] as? String) ?? "网关地址无效")
                    gatewayStatus = "✗ \(msg)"
                    gatewayStatusIsError = true
                    showToast("切换失败: \(msg)")
                    return
                }
                let host = (res.data?["host"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? extractHost(gw)
                let changed = host != gatewayHost
                gatewayHost = host
                if changed { zoneLabel = "" }
                gatewayStatus = "✓ 已切换到网关: \(host)"
                gatewayStatusIsError = false
                showToast("已切换到网关: \(host)")
                let zone = await fetchZoneLabel()
                if !zone.isEmpty { zoneLabel = zone }
                await refreshFromAgent()
            } else {
                let msg = formatApiError(res.message)
                gatewayStatus = "✗ \(msg)"
                gatewayStatusIsError = true
                showToast("切换失败: \(msg)")
            }
        }
    }

    func extractHost(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return "" }
        let normalized = s.contains("://") ? s : "https://\(s)"
        if let host = URL(string: normalized)?.host, !host.isEmpty { return host }
        return s
    }

    func syncBundle() {
        showToast("正在同步最新配置...")
        Task {
            _ = await ensureAgentStarted()
            let resp = await Task.detached { AgentBridge.syncBundle(force: true) }.value
            let nid = (resp["node_id"] as? String) ?? ""
            if !nid.isEmpty { readNodeNameFromBundle(nid) }
            if (resp["ok"] as? Bool) == true {
                let rev = (resp["bundle_revision"] as? NSNumber)?.intValue ?? bundleRevision
                bundleRevision = rev
                showToast("配置已同步 (rev \(rev))")
                await refreshFromAgent()
            } else {
                showToast("同步失败: \(formatSyncError((resp["error"] as? String) ?? "未知错误"))")
            }
        }
    }

    private func formatSyncError(_ raw: String) -> String {
        let msg = formatApiError(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = msg.lowercased()
        if lower.contains("no such file or directory")
            || lower.contains("load node private key")
            || lower.contains("active node_id missing") {
            return "尚未绑定设备，请先扫码或登录认领"
        }
        return msg
    }

    func diagnosticsText() -> String {
        let dir = effectiveConfDir()
        let nodeConf = dir.appendingPathComponent("node.conf")
        let hasNodeConf = FileManager.default.fileExists(atPath: nodeConf.path)
        let wsText = wsConnected ? "wss 已连接" : "wss 未连接"
        let hbText = heartbeatOk ? "正常" : (lastError.isEmpty ? "未上报" : "失败")
        var s = "配置目录: \(dir.path)" + (hasNodeConf ? " (✓ node.conf)" : " (✗ 缺 node.conf，请去【设置 → 节点配置 / 帐号配置】认领)")
        s += "\n网关: \(wsText) · 心跳: \(hbText)"
        s += "\n\(ReleaseComponents.summary)"
        s += "\n路由模式: \(selectedMode.title) · 出口 DNS: \(effectiveCustomDns)"
        s += "\n代理出口: \(proxyExitStatusText)"
        s += "\n本机节点: \(nodeId.isEmpty ? "—" : "\(displayNodeName(nodeId)) (\(nodeId)) · \(virtualIp.isEmpty ? "—" : virtualIp)")"
        s += "\n控制面: \(gatewayHost) · 观测 IP: \(observedIp.isEmpty ? "—" : observedIp)"
        s += "\n配置版本: rev \(bundleRevision) · 区域: \(region)"
        s += "\niOS 说明: 隧道作用于全部流量，按应用分流仅保存偏好"
        if !lastError.isEmpty { s += "\n最近错误: \(lastError)" }
        return s
    }

    func refreshLogText() {
        if let data = try? Data(contentsOf: AppGroupPaths.stdLogURL),
           let text = String(data: data, encoding: .utf8),
           !text.isEmpty {
            let lines = text.components(separatedBy: .newlines).suffix(80)
            logText = lines.joined(separator: "\n")
        } else {
            logText = ""
        }
    }

    func formatApiError(_ raw: String) -> String {
        if let idx = raw.firstIndex(of: "{"),
           let data = String(raw[idx...]).data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let msg = (obj["message"] as? String) ?? (obj["error"] as? String) ?? ""
            if !msg.isEmpty { return msg }
        }
        return raw
    }
}

// MARK: - Formatters

func fmtBytes(_ v: Int64) -> String {
    if v >= 1024 * 1024 * 1024 {
        return String(format: "%.2f GB", Double(v) / 1024.0 / 1024.0 / 1024.0)
    }
    if v >= 1024 * 1024 {
        return String(format: "%.1f MB", Double(v) / 1024.0 / 1024.0)
    }
    if v >= 1024 {
        return String(format: "%.1f KB", Double(v) / 1024.0)
    }
    return "\(v) B"
}

func fmtBytes(_ v: UInt64) -> String {
    fmtBytes(Int64(min(v, UInt64(Int64.max))))
}

func fmtDuration(_ sec: Int) -> String {
    let h = sec / 3600
    let m = (sec % 3600) / 60
    let s = sec % 60
    return String(format: "%02d:%02d:%02d", h, m, s)
}

func fmtAgo(_ ts: TimeInterval) -> String {
    let sec = max(0, Int(Date().timeIntervalSince1970 - ts))
    if sec < 60 { return "\(sec) 秒前" }
    if sec < 3600 { return "\(sec / 60) 分钟前" }
    return "\(sec / 3600) 小时前"
}
