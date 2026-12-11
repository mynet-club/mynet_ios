import SwiftUI

struct ContentView: View {
    @StateObject private var tunnel = TunnelManager()

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("配置状态 (App Group)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(tunnel.configSummary)
                            .font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack {
                            Button("从「文件」同步 conf/") {
                                tunnel.syncFromDocumentsFolder()
                            }
                            .buttonStyle(.bordered)

                            Button("刷新校验") {
                                tunnel.refreshConfigSummary()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                GroupBox("隧道控制") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(tunnel.statusSummary)
                            .font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)

                        HStack {
                            Button(tunnel.vpnStatus == .connected || tunnel.vpnStatus == .connecting ? "Stop GNB" : "Start GNB") {
                                tunnel.toggleTunnel()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(tunnel.vpnStatus == .connected ? .red : .blue)

                            Button("Rebind UDP") {
                                tunnel.sendRebind()
                            }
                            .buttonStyle(.bordered)
                            .disabled(tunnel.vpnStatus != .connected)
                        }

                        if let err = tunnel.lastError {
                            Text(err)
                                .font(.caption)
                                .foregroundColor(.red)
                        }
                    }
                }

                GroupBox("std.log (tail)") {
                    ScrollView {
                        Text(tunnel.logTail.isEmpty ? "(暂无日志)" : tunnel.logTail)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding()
            .navigationTitle("GNB iOS PoC")
        }
    }
}
