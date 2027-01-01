import Combine
import SwiftUI

struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var rebuildRequest: ClaimRequest?
    @State private var scannerVisible = false
    @State private var showAlbum = false

    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                HeaderView(model: model, onScan: { model.showScanner = true })
                tabContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.bg)
                BottomNav(model: model)
            }
            .background(Palette.bg.ignoresSafeArea())

            if let toast = model.toastText {
                ToastBanner(text: toast)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 86)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .preferredColorScheme(model.activeTab == 1 ? nil : .light)
        .sheet(isPresented: $showAlbum) {
            NavigationView {
                AlbumHome(model: model)
                    .navigationTitle("相册备份")
                    .toolbar { Button("完成") { showAlbum = false } }
            }.navigationViewStyle(.stack)
        }
        #if DEBUG
        .task {
            if ProcessInfo.processInfo.environment["MYNET_OPEN_ALBUM"] == "1" { showAlbum = true }
            guard ProcessInfo.processInfo.environment["MYNET_DEBUG_CONNECT"] == "1" else { return }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled && !model.running && !model.reconnecting {
                model.startTunnel()
            }
        }
        #endif
        .onReceive(ticker) { _ in
            model.tick()
            if model.activeTab == 2 && model.settingsSubTab == 6 {
                model.refreshLogText()
            }
        }
        .sheet(item: $model.sheet) { sheet in
            SheetHost(model: model, sheet: sheet)
        }
        .fullScreenCover(isPresented: $model.showScanner) {
            QRScannerView(
                onFound: { code in
                    model.showScanner = false
                    model.scannedToken = code
                    model.tokenResult = ""
                    model.switchSettingsSubTab(1)
                    model.showToast("扫码成功，已填入配对信息")
                },
                onCancel: { model.showScanner = false }
            )
        }
        .alert("选择绑定方式", isPresented: showing($model.claimChoice), presenting: model.claimChoice) { request in
            if request.canReuse {
                Button("使用原密钥绑定") { model.startClaimToken(raw: request.raw, mode: .reuse) }
            }
            Button("重建密钥", role: .destructive) { rebuildRequest = request }
            Button("取消", role: .cancel) { model.tokenResult = "已取消绑定" }
        } message: { request in
            Text(request.canReuse
                 ? "设备「\(request.device)」已有密钥。使用原密钥绑定会重新登记原公钥，保留本机私钥。"
                 : "该设备已有密钥。要使用原密钥，请取消并扫描含目标节点的二维码。")
        }
        .alert("确认重建密钥？", isPresented: showing($rebuildRequest), presenting: rebuildRequest) { request in
            Button("重建并绑定", role: .destructive) { model.startClaimToken(raw: request.raw, mode: .rebuild) }
            Button("取消", role: .cancel) { model.tokenResult = "已取消重建，原密钥保持不变" }
        } message: { request in
            Text("将替换「\(request.device)」的原密钥。使用旧密钥的设备将失联，对端需要重新同步公钥。")
        }
    }

    private func showing(_ request: Binding<ClaimRequest?>) -> Binding<Bool> {
        Binding(get: { request.wrappedValue != nil }, set: { if !$0 { request.wrappedValue = nil } })
    }

    @ViewBuilder
    private var tabContent: some View {
        switch model.activeTab {
        case 0: ConnectTab(model: model)
        case 1: NodesTab(model: model).background(Color(uiColor: .systemGroupedBackground))
        default: SettingsTab(model: model)
        }
    }
}

struct HeaderView: View {
    @ObservedObject var model: AppModel
    let onScan: () -> Void

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Palette.headerTop, Palette.headerBottom],
                startPoint: .leading,
                endPoint: .trailing
            )
            .ignoresSafeArea(edges: .top)

            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LinearGradient(colors: [Palette.blue, Palette.blueDark], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(.white)
                }
                .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 1) {
                    Text("MyNet")
                        .font(.system(size: 18.5, weight: .bold))
                        .foregroundColor(.white)
                    Text("私人加密组网")
                        .font(.system(size: 11.5))
                        .foregroundColor(Palette.textMuted)
                }

                Spacer(minLength: 6)

                if model.running && !model.virtualIp.isEmpty {
                    Button(action: { model.copyToClipboard(model.virtualIp) }) {
                        Text("● \(model.virtualIp)")
                            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(hex: "#86EFAC"))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(hex: "#14532D")))
                    }
                    .buttonStyle(.plain)
                }

                Button(action: onScan) {
                    Text("扫码")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.blue))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct BottomNav: View {
    @ObservedObject var model: AppModel

    private let tabs = ["连接", "节点", "设置"]

    var body: some View {
        VStack(spacing: 0) {
            DividerLine(color: Palette.border)
            HStack(spacing: 8) {
                ForEach(0..<tabs.count, id: \.self) { i in
                    let selected = model.activeTab == i
                    Button(action: { model.selectTab(i) }) {
                        Text(tabs[i])
                            .font(.system(size: 13.5, weight: selected ? .bold : .regular))
                            .foregroundColor(selected ? Palette.blueDark : Palette.textSecondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(selected ? Palette.blueSoft : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 6)
        }
        .background(Palette.card.ignoresSafeArea(edges: .bottom))
    }
}
