import SwiftUI

struct NodesTab: View {
    @ObservedObject var model: AppModel

    private var onlinePeers: [PeerInfo] {
        model.peers.filter { $0.online }.sorted { a, b in
            if a.direct != b.direct { return a.direct && !b.direct }
            return a.latencyMs < b.latencyMs
        }
    }

    private var offlinePeers: [PeerInfo] {
        model.peers.filter { !$0.online }
    }

    private var headerText: String {
        guard model.running else { return "互联设备" }
        if model.peers.isEmpty { return "互联设备" }
        return "互联设备（在线 \(onlinePeers.count) · 离线 \(offlinePeers.count)）"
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
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(headerText)
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundColor(Palette.textPrimary)
                    Spacer()
                    Button(action: { model.syncBundle() }) {
                        Text("同步配置")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(Palette.blue)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.blueSoft))
                    }
                    .buttonStyle(.plain)
                }

                VStack(alignment: .leading, spacing: 0) {
                    if !model.running {
                        emptyHint("连接后可查看实时互联设备、直连/中继状态与延迟。")
                    } else if model.peers.isEmpty {
                        emptyHint("正在探测互联节点...")
                    } else {
                        if let selfPeer {
                            PeerRowCard(peer: selfPeer, online: true, isSelf: true, name: model.displayNodeName(selfPeer.id))
                                .onTapGesture { model.sheet = .peerDetail(selfPeer) }
                        }
                        if !onlinePeers.isEmpty {
                            groupLabel("在线 \(onlinePeers.count)", Palette.greenDark)
                            ForEach(onlinePeers) { p in
                                PeerRowCard(peer: p, online: true, isSelf: false, name: model.displayNodeName(p.id))
                                    .onTapGesture { model.sheet = .peerDetail(p) }
                            }
                        }
                        if !offlinePeers.isEmpty {
                            Button(action: { model.offlineExpanded.toggle() }) {
                                Text(model.offlineExpanded ? "离线 \(offlinePeers.count)  ▾ 收起" : "离线 \(offlinePeers.count)  ▸ 展开")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(Palette.textMuted)
                                    .padding(.top, 10)
                                    .padding(.bottom, 6)
                            }
                            .buttonStyle(.plain)
                            if model.offlineExpanded {
                                ForEach(offlinePeers) { p in
                                    PeerRowCard(peer: p, online: false, isSelf: false, name: model.displayNodeName(p.id))
                                        .onTapGesture { model.sheet = .peerDetail(p) }
                                }
                            }
                        }
                    }
                }
                .cardStyle(padding: 14)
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

struct PeerRowCard: View {
    let peer: PeerInfo
    let online: Bool
    let isSelf: Bool
    let name: String

    private var ip: String { peer.ip.isEmpty ? "-" : peer.ip }

    private var titleText: String {
        if isSelf && name != peer.id { return "\(name)（本机）  \(ip)" }
        if name != peer.id { return "\(name)  (\(ip))" }
        return ip
    }

    private var badge: (text: String, fg: Color, bg: Color, a11y: String) {
        if isSelf { return ("本机", Palette.blueDark, Palette.blueSoft2, "本机") }
        let code = peer.pathBadgeCode
        let a11yDelay = code != "N" && peer.latencyMs > 0 ? " \(peer.latencyMs)ms" : ""
        let a11y = "\(peer.pathFullLabel)\(a11yDelay)"
        switch code {
        case "L": return (peer.pathBadge, Color(hex: "#2563EB"), Color(hex: "#DBEAFE"), a11y)
        case "D": return (peer.pathBadge, Color(hex: "#15803D"), Color(hex: "#DCFCE7"), a11y)
        case "R": return (peer.pathBadge, Color(hex: "#B45309"), Color(hex: "#FEF3C7"), a11y)
        default:  return ("N", Color(hex: "#64748B"), Color(hex: "#E2E8F0"), a11y)
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(titleText)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(Palette.textPrimary)
                    .lineLimit(1)
                Text("↓\(fmtBytes(peer.rx)) ↑\(fmtBytes(peer.tx)) · ID \(peer.id)")
                    .font(.system(size: 11.5))
                    .foregroundColor(Palette.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(badge.text)
                .pillStyle(badge.bg, badge.fg, size: 11)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel(badge.a11y)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.surface))
        .opacity(online ? 1 : 0.62)
        .padding(.bottom, 8)
        .contentShape(Rectangle())
    }
}
