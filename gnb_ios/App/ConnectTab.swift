import SwiftUI

struct PolicyRow: View {
    let label: String
    let value: String
    var valueColor: Color = Palette.textPrimary
    var showChevron: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 8) {
                Text(label)
                    .font(.system(size: 13))
                    .foregroundColor(Palette.textSecondary)
                Spacer(minLength: 8)
                Text(value)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(valueColor)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                if showChevron {
                    Text("›")
                        .font(.system(size: 16))
                        .foregroundColor(Palette.textMuted)
                }
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ConnectTab: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !model.hasConf && !model.running {
                    onboardingCard
                }
                if model.hasBundleUpdate {
                    bundleBanner
                }
                heroCard
                networkPolicyCard
            }
            .padding(16)
        }
    }

    // MARK: - Onboarding

    private var onboardingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("欢迎使用 MyNet")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(Palette.blueInk)
            Text("当前手机尚未绑定设备。扫码认领或登录账号选择空闲节点，30 秒即可安全组网。")
                .font(.system(size: 13))
                .foregroundColor(Palette.textBody)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("扫码绑定") {
                    model.showScanner = true
                }
                .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 40))

                Button("账号登录") {
                    model.switchSettingsSubTab(0)
                }
                .buttonStyle(PrimaryButtonStyle(bg: Palette.blueSoft2, fg: Palette.blueInk, radius: 10, height: 40))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.blueSoft))
    }

    private var bundleBanner: some View {
        HStack(spacing: 8) {
            Text("云端组网配置已更新，重连即可生效")
                .font(.system(size: 13))
                .foregroundColor(Palette.amberDark)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button("立即重连") {
                model.showToast("正在应用新配置重连...")
                model.reconnectIfRunning()
            }
            .buttonStyle(PrimaryButtonStyle(bg: Palette.amber, radius: 8, height: 32))
            .frame(width: 76)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.amberSoft))
    }

    // MARK: - Hero card

    private var statusBadge: (text: String, color: Color) {
        if model.reconnecting {
            return ("● 正在重连...", Palette.amber)
        }
        if model.running {
            if model.waitingForReply { return ("● 目标暂未回包", Palette.amber) }
            return ("● 隧道已连接", Palette.green)
        }
        if model.tunnelError {
            return ("● 连接失败", Palette.red)
        }
        return ("● 未连接", Palette.textSecondary)
    }

    private var onlinePeers: Int {
        model.running ? model.peers.filter { $0.online }.count : 0
    }

    private var totalPeers: Int {
        model.running ? model.peers.count : 0
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                Text(statusBadge.text)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(statusBadge.color)

                Spacer(minLength: 4)

                Button(action: { model.syncBundle() }) {
                    Text("同步")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Color(hex: "#0369A1"))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(hex: "#E0F2FE")))
                }
                .buttonStyle(.plain)

                Button(action: { model.sheet = .deviceSwitcher }) {
                    Text("切换 / 添加设备")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Palette.blueDark)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.blueSoft2))
                }
                .buttonStyle(.plain)
            }

            Text(nodeTitle)
                .font(.system(size: 19, weight: .bold))
                .foregroundColor(Palette.textPrimary)
                .padding(.top, 8)

            Text(model.running && !model.virtualIp.isEmpty ? model.virtualIp : "—")
                .font(.system(size: 21, weight: .bold, design: .monospaced))
                .foregroundColor(model.running && !model.virtualIp.isEmpty ? Palette.blueDark : Palette.textMuted)
                .padding(.top, 2)
                .contentShape(Rectangle())
                .onTapGesture {
                    if model.running && !model.virtualIp.isEmpty {
                        model.copyToClipboard(model.virtualIp)
                    }
                }

            VStack(alignment: .leading, spacing: 0) {
                MetaRow(label: "节点 ID", value: model.nodeId.isEmpty ? "—" : model.nodeId)
                MetaRow(label: "账号", value: model.loggedIn ? (model.email.isEmpty ? "—" : model.email) : "免登录设备")
                MetaRow(label: "控制面", value: model.wsConnected ? "WS 已连" : "WS 未连")
                MetaRow(label: "心跳", value: model.heartbeatText)
                if model.selectedMode != .global {
                    MetaRow(
                        label: model.metaDomesticLabel,
                        value: model.observedIp.isEmpty ? "—" : model.observedIp,
                        valueColor: model.observedIp.isEmpty ? Palette.textMuted : Palette.textPrimary,
                        onTap: { if !model.observedIp.isEmpty { model.copyToClipboard(model.observedIp) } }
                    )
                }
                if model.selectedMode != .rule && model.exitLinkState != .localOnly && !model.proxyExitId.isEmpty {
                    MetaRow(
                        label: model.exitLinkState == .reachable ? "出口节点 IP" : "代理出口",
                        value: model.metaProxyIpText().text,
                        valueColor: model.metaProxyIpText().color,
                        onTap: {
                            let wan = model.currentProxyExitWanIp
                            if !wan.isEmpty { model.copyToClipboard(wan) }
                        }
                    )
                }
                MetaRow(
                    label: "提示",
                    value: model.lastError.isEmpty ? "—" : model.formatApiError(model.lastError),
                    valueColor: model.lastError.isEmpty ? Palette.textMuted : Color(hex: "#B45309")
                )
            }
            .padding(.top, 4)

            metricsRow

            Button(action: { model.toggleConnection() }) {
                Text(model.running || model.reconnecting ? "断开连接" : "一键连接")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(model.running || model.reconnecting ? Palette.red : Palette.green)
                    )
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
        }
        .cardStyle(padding: 16)
    }

    private var nodeTitle: String {
        if !model.nodeId.isEmpty {
            return model.displayNodeName(model.nodeId)
        }
        if model.hasConf { return "本地配置节点" }
        return "未绑定设备"
    }

    private var metricsRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                metricCell(label: "已连接", value: model.running ? fmtDuration(model.uptimeSeconds) : "00:00:00")
                metricCell(label: "在线设备", value: "\(onlinePeers) / \(totalPeers)")
                metricCell(label: "实时速率", value: model.running ? model.speedText : "0 B/s")
            }
            Text(model.running ? "累计流量: ↓ \(fmtBytes(model.totalRx))  ↑ \(fmtBytes(model.totalTx))" : "累计流量: —")
                .font(.system(size: 11.5))
                .foregroundColor(Palette.textSecondary)
                .padding(.top, 6)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.surface))
        .padding(.top, 12)
    }

    private func metricCell(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(Palette.textSecondary)
            Text(value)
                .font(.system(size: 13.5, weight: .bold))
                .foregroundColor(Palette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Network policy

    private var networkPolicyCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionTitle("网络策略")
                .padding(.bottom, 4)

            PolicyRow(label: "路由模式", value: model.selectedMode.summary) {
                model.sheet = .routeMode
            }
            DividerLine()
            PolicyRow(
                label: "代理出口",
                value: model.proxyExitStatusText,
                valueColor: model.proxyExitStatusColor
            ) {
                model.sheet = .proxyExit
            }
            DividerLine()
            Toggle("Probe 智能组网", isOn: Binding(
                get: { model.probeEnabled }, set: { model.setProbeEnabled($0) }
            ))
            .font(.system(size: 13))
            .padding(.vertical, 8)
            if !model.probeIndexHint.isEmpty {
                Text(model.probeIndexHint).font(.caption).foregroundColor(.orange)
            }
            if model.probeEnabled && !model.probeSummary.isEmpty {
                Text(model.probeSummary).font(.caption).foregroundColor(Palette.textSecondary)
            }
            Text(model.probeEnabled ? "仅按网关授权探测，策略失效时暂停。断开后可更改。" : "默认探测。启用后由网关按需授权，下次连接生效。")
                .font(.caption)
                .foregroundColor(Palette.textMuted)
                .padding(.bottom, 10)
            DividerLine()
            PolicyRow(label: "智能 DNS", value: model.cleanDnsStatusText()) {
                model.sheet = .cleanDns
            }
            DividerLine()
            PolicyRow(
                label: "网络质量",
                value: model.networkQuality.text,
                valueColor: model.networkQuality.color,
                showChevron: false
            ) {
                model.refreshNow()
                model.showToast("已刷新网络状态")
            }
        }
        .cardStyle(padding: 16)
    }
}
