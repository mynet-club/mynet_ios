import SwiftUI

struct NodesTab: View {
    @ObservedObject var model: AppModel

    private var profiles: [String: CloudNodeItem] {
        Dictionary(model.cloudNodesCache.map { ($0.nodeId, $0) }, uniquingKeysWith: { _, new in new })
    }

    private var onlinePeers: [PeerInfo] {
        model.peers.filter { $0.id != model.nodeId && $0.pathBadgeCode != "N" }
    }

    private var offlinePeers: [PeerInfo] {
        model.peers.filter { $0.id != model.nodeId && $0.pathBadgeCode == "N" }
    }

    private var headerText: String {
        guard model.running else { return "互联设备" }
        if model.peers.isEmpty { return "互联设备" }
        return "互联设备（已连接 \(onlinePeers.count) · 未连接 \(offlinePeers.count)）"
    }

    private var selfPeer: PeerInfo? {
        guard !model.nodeId.isEmpty else { return nil }
        return PeerInfo(
            id: model.nodeId,
            ip: model.running ? model.virtualIp : "",
            wanIp: "",
            direct: true,
            latencyMs: 0,
            rx: 0,
            tx: 0,
            lastSeen: UInt64(Date().timeIntervalSince1970)
        )
    }

    var body: some View {
        let byID = profiles
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(headerText)
                        .font(.subheadline.bold())
                        .foregroundColor(.primary)
                    Spacer()
                    Button(action: { model.syncBundle() }) {
                        Text("同步配置")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(Palette.blue)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.blueSoft))
                    }
                    .buttonStyle(.plain).frame(minHeight: 44)
                }

                VStack(alignment: .leading, spacing: 0) {
                    if !model.running {
                        emptyHint("连接后可查看互联设备、链路与延迟。")
                    } else {
                        if let selfPeer {
                            PeerRowCard(peer: selfPeer, profile: byID[selfPeer.id], isSelf: true, name: model.displayNodeName(selfPeer.id))
                                .onTapGesture { model.sheet = .peerDetail(selfPeer) }
                        }
                        if model.peers.isEmpty { emptyHint("正在探测互联节点...") }
                        if !onlinePeers.isEmpty {
                            groupLabel("已连接 \(onlinePeers.count)", Palette.greenDark)
                            ForEach(onlinePeers) { p in
                                PeerRowCard(peer: p, profile: byID[p.id], isSelf: false, name: model.displayNodeName(p.id))
                                    .onTapGesture { model.sheet = .peerDetail(p) }
                            }
                        }
                        if !offlinePeers.isEmpty {
                            Button(action: { model.offlineExpanded.toggle() }) {
                                Text(model.offlineExpanded ? "未连接 \(offlinePeers.count)  ▾ 收起" : "未连接 \(offlinePeers.count)  ▸ 展开")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(.secondary)
                                    .padding(.top, 10)
                                    .padding(.bottom, 6)
                            }
                            .buttonStyle(.plain)
                            if model.offlineExpanded {
                                ForEach(offlinePeers) { p in
                                    PeerRowCard(peer: p, profile: byID[p.id], isSelf: false, name: model.displayNodeName(p.id))
                                        .onTapGesture { model.sheet = .peerDetail(p) }
                                }
                            }
                        }
                    }
                }
                .cardStyle(fill: Color(uiColor: .secondarySystemGroupedBackground), stroke: Color(uiColor: .separator), padding: 10)
                .onAppear { if model.loggedIn { _ = model.cloudNodes() } }
            }
            .padding(16)
        }
    }

    private func emptyHint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundColor(Palette.textSecondary)
            .padding(.top, 6)
            .padding(.bottom, 4)
    }

    private func groupLabel(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .bold))
            .foregroundColor(color)
            .padding(.top, 10)
            .padding(.bottom, 6)
    }
}

struct DeviceTile: View {
    let profile: CloudNodeItem?
    let name: String
    let isSelf: Bool
    private var kind: DeviceKind {
        if isSelf { return UIDevice.current.userInterfaceIdiom == .pad ? .tablet : .phone }
        return DeviceKind.resolve(platform: profile?.platform ?? "",
                                  hints: (profile?.hardware ?? "") + " " + (profile?.name ?? name))
    }

    var body: some View {
        let device = kind
        let online = isSelf || profile?.managementOnline == true
        let color = online ? Color(hex: device.tint) : Color.secondary
        Image(device.asset)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundColor(color)
            .frame(width: 26, height: 26)
            .frame(width: 40, height: 40)
            .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 11))
            .accessibilityHidden(true)
    }
}

struct PeerRowCard: View {
    let peer: PeerInfo
    let profile: CloudNodeItem?
    let isSelf: Bool
    let name: String
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric private var column: CGFloat = 62
    private var dark: Bool { scheme == .dark }
    private var management: String { profile?.managementLabel ?? "管理未知" }
    private var badge: (Color, Color) {
        func pair(_ fg: String, _ bg: String) -> (Color, Color) { (Color(hex: fg), Color(hex: bg)) }
        switch isSelf ? "L" : peer.pathBadgeCode {
        case "L": return dark ? pair("#60A5FA","#172F59") : pair("#2563EB","#DBEAFE")
        case "D": return dark ? pair("#4ADE80","#123D32") : pair("#15803D","#DCFCE7")
        case "T": return dark ? pair("#C4B5FD","#35245F") : pair("#7C3AED","#EDE9FE")
        case "R": return dark ? pair("#FBBF24","#503415") : pair("#B45309","#FEF3C7")
        default: return dark ? pair("#94A3B8","#334155") : pair("#64748B","#E2E8F0")
        }
    }
    private func delayColor(_ ms: Int) -> Color {
        Color(hex: ms <= 150 ? (dark ? "#4ADE80" : "#15803D") :
              ms <= 400 ? (dark ? "#FBBF24" : "#D97706") : (dark ? "#F87171" : "#DC2626"))
    }
    private var statusAccessibilityLabel: String {
        if isSelf { return "本机" }
        let code = peer.pathBadgeCode
        let label = code == "T" && peer.connectionStatus == "relay"
            ? "TCP 连接（UTC · TCP，中继）"
            : peer.pathFullLabel
        var parts = [management, "\(code)，\(label)"]
        if let rtt = peer.displayRTT { parts.append("\(rtt)毫秒") }
        if code == "L" { parts.append("LAN2 当前端点已验证") }
        return parts.joined(separator: "，")
    }
    private var iconView: some View {
        DeviceTile(profile: profile, name: name, isSelf: isSelf)
            .overlay(alignment: .bottomTrailing) {
                if !isSelf {
                    Circle().fill(profile?.managementOnline == true ? Color.green : Color.gray)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 2))
                }
            }
            .accessibilityHidden(true)
    }
    private var badgePill: some View {
        Text(isSelf ? "本机" : peer.pathBadgeCode)
            .font(.caption.bold())
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, isSelf ? 6 : 4)
            .frame(minWidth: isSelf ? 40 : 28, minHeight: 22)
            .foregroundColor(badge.0)
            .background(badge.1, in: RoundedRectangle(cornerRadius: 6))
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        iconView
                        Text(name == peer.id ? "未命名设备" : name)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(peer.ip.isEmpty ? "—" : peer.ip)
                        .font(.footnote.monospacedDigit())
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 3) {
                        badgePill
                        if !isSelf {
                            Text(peer.displayRTT.map { "\($0)ms" } ?? " ")
                                .font(.caption.monospacedDigit())
                                .lineLimit(1)
                                .foregroundColor(delayColor(peer.displayRTT ?? 0))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(statusAccessibilityLabel)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 10) {
                    iconView
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name == peer.id ? "未命名设备" : name).font(.subheadline.weight(.medium))
                            .foregroundColor(.primary).lineLimit(1)
                        Text(peer.ip.isEmpty ? "—" : peer.ip).font(.footnote.monospacedDigit())
                            .foregroundColor(.secondary).lineLimit(1).minimumScaleFactor(0.55)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(spacing: 3) {
                        badgePill
                        if !isSelf {
                            Text(peer.displayRTT.map { "\($0)ms" } ?? " ")
                                .font(.caption.monospacedDigit())
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(delayColor(peer.displayRTT ?? 0))
                        }
                    }.frame(minWidth: min(column, 100))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(statusAccessibilityLabel)
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 8).frame(minHeight: 72)
        .background(isSelf ? badge.1.opacity(0.65) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .bottom) { if !isSelf { Divider().padding(.leading, 58) } }
        .contentShape(Rectangle()).accessibilityAddTraits(.isButton)
    }
}
