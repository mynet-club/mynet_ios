import SwiftUI
import UIKit

struct InputField: View {
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false
    var keyboard: UIKeyboardType = .default
    var mono: Bool = false

    var body: some View {
        Group {
            if secure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
                    .keyboardType(keyboard)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
            }
        }
        .font(.system(size: 13.5, design: mono ? .monospaced : .default))
        .foregroundColor(Palette.textPrimary)
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Palette.border, lineWidth: 1)
                )
        )
    }
}

struct TextAreaField: View {
    let placeholder: String
    @Binding var text: String
    var minHeight: CGFloat = 76

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.system(size: 13))
                    .foregroundColor(Palette.textMuted)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .allowsHitTesting(false)
            }
            PlainTextEditor(text: $text)
                .frame(minHeight: minHeight)
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Palette.border, lineWidth: 1)
                )
        )
    }
}

private struct PlainTextEditor: UIViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.backgroundColor = .clear
        tv.font = UIFont.systemFont(ofSize: 13)
        tv.textColor = UIColor(red: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 1)
        tv.autocapitalizationType = .none
        tv.autocorrectionType = .no
        tv.spellCheckingType = .no
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.smartInsertDeleteType = .no
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 5, bottom: 8, right: 5)
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        private let parent: PlainTextEditor

        init(_ parent: PlainTextEditor) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
        }
    }
}

// MARK: - 0. 帐号配置

struct AccountPanel: View {
    @ObservedObject var model: AppModel
    @State private var emailInput = ""
    @State private var passwordInput = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 0) {
                    SectionTitle("账号登录")

                    if model.loggedIn {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("已登录")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundColor(Palette.greenDark)
                            Text(model.email.isEmpty ? "—" : model.email)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(Palette.textPrimary)
                                .padding(.top, 2)
                                .padding(.bottom, 8)
                            Button("退出登录") { model.runLogout() }
                                .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 40))
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 12)
                        .padding(.bottom, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.greenBg))
                        .padding(.top, 10)
                        .padding(.bottom, 10)
                    } else {
                        VStack(spacing: 10) {
                            InputField(placeholder: "账号邮箱", text: $emailInput, keyboard: .emailAddress)
                            InputField(placeholder: "密码", text: $passwordInput, secure: true)
                        }
                        .padding(.top, 10)
                        HStack(spacing: 8) {
                            Button("登录") {
                                model.runLogin(email: emailInput, password: passwordInput)
                            }
                            .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 42))
                            Button("退出登录") { model.runLogout() }
                                .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 42))
                                .frame(width: 100)
                        }
                        .padding(.top, 12)
                    }

                    if !model.authResult.isEmpty {
                        Text(model.authResult)
                            .font(.system(size: 12.5))
                            .foregroundColor(Palette.textBody)
                            .padding(.top, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .cardStyle()
            }
            .padding(16)
        }
        .onAppear {
            if emailInput.isEmpty && !model.email.isEmpty { emailInput = model.email }
        }
    }
}

// MARK: - 1. 节点配置

struct BindPanel: View {
    @ObservedObject var model: AppModel
    @State private var tokenInput = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("配对码获取与本地密钥安全说明")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(Palette.blueInk)
                    Text("1. 获取方式：在 PC 端 MyNet 桌面端 / 控制台 →「我的设备」→ 目标节点详情 → 点击「签发装机令牌」，获取 10 分钟有效的一次性配对码或本地生成的二维码。\n2. 私钥零上云：二维码与配对码仅含「网关地址 + 一次性认领票据」，绝不包含私钥；本机扫码后将在手机本地离线生成 Ed25519 密钥对，仅上传公钥完成绑定，私钥永不离机。")
                        .font(.system(size: 12))
                        .foregroundColor(Palette.textBody)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.blueSoft))

                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle("扫码 / 配对码免登录绑定")
                    TextAreaField(
                        placeholder: "粘贴 64 位配对码 / mynet node claim --token ... / mynet://claim?...",
                        text: $tokenInput,
                        minHeight: 80
                    )
                    HStack(spacing: 6) {
                        Button("粘贴") {
                            if let s = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                                tokenInput = s
                                model.showToast("已粘贴剪贴板内容")
                            } else {
                                model.showToast("剪贴板为空")
                            }
                        }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 40))

                        Button("内置扫码") {
                            model.showScanner = true
                        }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 40))

                        Button("立即绑定") {
                            model.runClaimToken(raw: tokenInput)
                        }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.green, radius: 10, height: 40))
                    }
                    .padding(.top, 2)

                    if !model.tokenResult.isEmpty {
                        Text(model.tokenResult)
                            .font(.system(size: 12.5))
                            .foregroundColor(Palette.textBody)
                            .padding(.top, 2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .cardStyle()
            }
            .padding(16)
        }
        .onChange(of: model.scannedToken) { code in
            if let code, !code.isEmpty {
                tokenInput = code
                model.scannedToken = nil
                model.tokenResult = ""
            }
        }
        .onAppear {
            if let code = model.scannedToken, !code.isEmpty {
                tokenInput = code
                model.scannedToken = nil
                model.tokenResult = ""
            }
        }
    }
}

// MARK: - 2. 网关配置

struct GatewayPanel: View {
    @ObservedObject var model: AppModel
    @State private var editing = false
    @State private var gatewayInput = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 0) {
                    SectionTitle("网关地址")
                    Text("按网关域名自动识别所属网络区，无需手动填写网络区 ID。")
                        .font(.system(size: 12))
                        .foregroundColor(Palette.textSecondary)
                        .padding(.top, 4)
                        .padding(.bottom, 10)

                    HStack(spacing: 8) {
                        Text(model.zoneLabel.isEmpty ? "当前网关：\(model.gatewayHost.isEmpty ? model.defaultGatewayHost : model.gatewayHost)" : "当前网络区：\(model.zoneLabel)")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(Palette.blueDark)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button(editing ? "收起" : "修改") {
                            editing.toggle()
                        }
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(Palette.blue)
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.blueSoft))
                    .padding(.bottom, 10)

                    if editing {
                        HStack(spacing: 8) {
                            TextField("输入网关域名，如 gw.mynet.club", text: $gatewayInput)
                                .font(.system(size: 13))
                                .foregroundColor(Palette.textPrimary)
                                .keyboardType(.URL)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                            Button("应用") {
                                model.runSaveGateway(gatewayInput)
                                if model.extractHost(gatewayInput) == model.gatewayHost {
                                    editing = false
                                }
                            }
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.blueDark))
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.surface))
                    }

                    if !model.gatewayStatus.isEmpty {
                        Text(model.gatewayStatus)
                            .font(.system(size: 12))
                            .foregroundColor(model.gatewayStatusIsError ? Palette.red : (model.gatewayStatus.hasPrefix("✓") ? Palette.greenDark : Palette.textSecondary))
                            .padding(.top, 8)
                    }
                }
                .cardStyle()
            }
            .padding(16)
        }
        .onAppear {
            gatewayInput = model.gatewayHost.isEmpty ? model.defaultGatewayHost : model.gatewayHost
        }
    }
}

// MARK: - 3. 域名加速

struct DomainPanel: View {
    @ObservedObject var model: AppModel
    @State private var dnsText = ""
    @State private var proxyDomains = ""
    @State private var directDomains = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    SectionTitle("出口 DNS（海外/全局）")
                    TextField("自定义 DNS（逗号分隔；默认 1.1.1.1, 8.8.8.8）", text: $dnsText)
                        .font(.system(size: 13))
                        .keyboardType(.numbersAndPunctuation)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.white)
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Palette.border, lineWidth: 1))
                        )
                    Button("保存 DNS 设置") {
                        model.saveDnsAndApps(dns: dnsText, mode: model.appProxyMode, apps: model.selectedApps)
                    }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 42))
                }
                .cardStyle()

                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle("智能 DNS 域名分流")
                    Text("每行一个域名（自动匹配子域）。优先级：强制直连例外 > 强制走出口 > 云端基线")
                        .font(.system(size: 11.5))
                        .foregroundColor(Palette.textSecondary)
                    TextAreaField(placeholder: "强制走出口域名（如 internal.example.com）", text: $proxyDomains, minHeight: 78)
                    TextAreaField(placeholder: "强制直连例外域名（如 mycompany.com）", text: $directDomains, minHeight: 56)
                    HStack(spacing: 6) {
                        Button("保存域名规则") {
                            if model.saveCustomDomains(proxyText: proxyDomains, directText: directDomains) {
                                proxyDomains = model.customProxyDomains
                                directDomains = model.customDirectDomains
                            }
                        }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 40))
                        Button("刷新云端规则") {
                            model.refreshCloudDomains()
                        }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 40))
                    }
                    .padding(.top, 2)
                }
                .cardStyle()
            }
            .padding(16)
        }
        .onAppear {
            if dnsText.isEmpty { dnsText = model.customDns }
            if proxyDomains.isEmpty { proxyDomains = model.customProxyDomains }
            if directDomains.isEmpty { directDomains = model.customDirectDomains }
        }
    }
}

// MARK: - 4. 应用分流

struct AppProxyPanel: View {
    @ObservedObject var model: AppModel

    private var pickTitle: String {
        switch model.appProxyMode {
        case .all: return "全部应用均走隧道"
        case .allow: return "选择走隧道的应用（已选 \(model.selectedApps.count)）"
        case .deny: return "选择不走隧道的应用（已选 \(model.selectedApps.count)）"
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 0) {
                    SectionTitle("应用分流")
                    Text("选择哪些 App 走 MyNet 加密隧道（iOS 系统不支持按应用 VPN 分流，当前仅保存偏好，策略将作用于全部流量）")
                        .font(.system(size: 12))
                        .foregroundColor(Palette.textSecondary)
                        .padding(.top, 4)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        ForEach(AppProxyMode.allCases, id: \.rawValue) { m in
                            let active = model.appProxyMode == m
                            Button(m.label) {
                                model.appProxyMode = m
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(active ? .white : Palette.textBody)
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(active ? Palette.blueDark : Palette.slateSoft))
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 10)

                    Button(pickTitle) {
                        model.sheet = .appPicker
                    }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textPrimary, radius: 10, height: 40))
                    .disabled(model.appProxyMode == .all)
                    .opacity(model.appProxyMode == .all ? 0.6 : 1)

                    Button("保存应用分流策略") {
                        model.saveDnsAndApps(dns: model.customDns, mode: model.appProxyMode, apps: model.selectedApps)
                    }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 42))
                    .padding(.top, 12)
                }
                .cardStyle()
            }
            .padding(16)
        }
    }
}

// MARK: - 5. 诊断

struct DiagPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 0) {
                    SectionTitle("运行诊断")
                    Text(model.diagnosticsText())
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(Palette.textBody)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)
                        .padding(.bottom, 12)
                    Button("复制诊断信息") {
                        model.copyToClipboard(model.diagnosticsText(), label: "诊断信息")
                    }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.textPrimary, radius: 10, height: 40))
                }
                .cardStyle()
            }
            .padding(16)
        }
    }
}

// MARK: - 6. 日志

struct LogPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 0) {
                    SectionTitle("运行日志 (std.log)")
                    HStack(spacing: 6) {
                        Button("刷新日志") {
                            model.refreshLogText()
                            model.showToast("日志已刷新")
                        }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 38))
                        Button("复制日志") {
                            model.copyToClipboard(model.logText, label: "诊断日志")
                        }
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.textPrimary, radius: 10, height: 38))
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 8)

                    Text(model.logText.isEmpty ? "(暂无 std.log 诊断日志)" : model.logText)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(Color(hex: "#1E293B"))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.surface))
                }
                .cardStyle()
            }
            .padding(16)
        }
        .onAppear { model.refreshLogText() }
    }
}

// MARK: - 7. 关于

struct AboutPanel: View {
    @ObservedObject var model: AppModel

    private var versionName: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
    }

    private var buildNumber: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 0) {
                    SectionTitle(ReleaseComponents.displayName)
                    Text("系统版本号：\(versionName) · 构建号 \(buildNumber)\n\(ReleaseComponents.summary)\n升级方式：内嵌组件随应用更新。请从原安装渠道（如 TestFlight 或 App Store）获取新版。\n当前区域：\(model.region == "international" ? "海外 (international)" : "中国大陆 (domestic)")\n智能 DNS：198.18.0.53（国内直连 / 海外走出口）")
                        .font(.system(size: 13))
                        .foregroundColor(Palette.textBody)
                        .lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)
                }
                .cardStyle()
            }
            .padding(16)
        }
    }
}
