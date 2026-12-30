import SwiftUI
import WebKit

struct SettingsTab: View {
    @ObservedObject var model: AppModel
    @State private var showTransfer = false

    var body: some View {
        ZStack {
            if let sub = model.settingsSubTab {
                detailView(sub)
            } else {
                menuView
                    .sheet(isPresented: $showTransfer) {
                        NavigationView {
                            TransferPanel().navigationTitle("MyNet").navigationBarTitleDisplayMode(.inline)
                                .toolbar { Button("完成") { showTransfer = false } }
                        }
                    }
            }
        }
    }

    private var versionString: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
    }

    private var authSummary: String {
        if model.loggedIn {
            return model.email.isEmpty ? "已登录" : model.email
        }
        return "未登录"
    }

    private var bindSummary: String {
        if model.nodeId.isEmpty { return "尚未绑定设备" }
        return "节点 \(model.displayNodeName(model.nodeId)) (\(model.nodeId))"
    }

    private var gatewaySummary: String {
        if !model.zoneLabel.isEmpty { return model.zoneLabel }
        return model.gatewayHost
    }

    private var domainSummary: String {
        let dns = model.customDns.trimmingCharacters(in: .whitespaces)
        if !dns.isEmpty { return "DNS \(dns) · 自定义域名" }
        return "智能分流域名与出口 DNS"
    }

    private var appSummary: String {
        switch model.appProxyMode {
        case .all: return "全部应用"
        case .allow: return "仅选中 \(model.selectedApps.count) 个应用"
        case .deny: return "排除 \(model.selectedApps.count) 个应用"
        }
    }

    private var menuView: some View {
        ScrollView {
            VStack(spacing: 12) {
                VStack(spacing: 0) {
                    SettingsMenuRow(title: "文件快传与相册备份", subtitle: "好友收发 · 备份所选照片和视频") { showTransfer = true }
                    DividerLine()
                    SettingsMenuRow(title: "帐号配置", subtitle: authSummary) { model.switchSettingsSubTab(0) }
                    DividerLine()
                    SettingsMenuRow(title: "节点配置", subtitle: bindSummary) { model.switchSettingsSubTab(1) }
                    DividerLine()
                    SettingsMenuRow(title: "网关配置", subtitle: gatewaySummary) { model.switchSettingsSubTab(2) }
                }
                .cardStyle()

                VStack(spacing: 0) {
                    SettingsMenuRow(title: "域名加速", subtitle: domainSummary) { model.switchSettingsSubTab(3) }
                    DividerLine()
                    SettingsMenuRow(title: "应用分流", subtitle: appSummary) { model.switchSettingsSubTab(4) }
                }
                .cardStyle()

                VStack(spacing: 0) {
                    SettingsMenuRow(title: "诊断", subtitle: "运行状态与配置检查") { model.switchSettingsSubTab(5) }
                    DividerLine()
                    SettingsMenuRow(title: "日志", subtitle: "查看 std.log 实时输出") { model.switchSettingsSubTab(6) }
                }
                .cardStyle()

                VStack(spacing: 0) {
                    SettingsMenuRow(title: "关于", subtitle: "MyNet v\(versionString)") { model.switchSettingsSubTab(7) }
                }
                .cardStyle()
            }
            .padding(16)
        }
    }

    private func detailView(_ sub: Int) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button(action: { model.showSettingsMenu() }) {
                    Text("‹ 返回")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(Palette.blue)
                        .padding(.vertical, 4)
                        .padding(.leading, 4)
                        .padding(.trailing, 12)
                }
                .buttonStyle(.plain)
                Text(model.settingsTitle(sub))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Palette.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Palette.card)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Palette.border).frame(height: 1)
            }

            Group {
                switch sub {
                case 0: AccountPanel(model: model)
                case 1: BindPanel(model: model)
                case 2: GatewayPanel(model: model)
                case 3: DomainPanel(model: model)
                case 4: AppProxyPanel(model: model)
                case 5: DiagPanel(model: model)
                case 6: LogPanel(model: model)
                default: AboutPanel(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct TransferPanel: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        if let url = URL(string: LocalApiClient.baseURL + "/api/v1/xfer/open") {
            view.load(URLRequest(url: url))
        }
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
