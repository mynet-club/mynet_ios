import Foundation
@preconcurrency import NetworkExtension
import Combine

@MainActor
final class TunnelManager: ObservableObject {
    @Published var vpnStatus: NEVPNStatus = .invalid
    @Published var statusSummary: String = "STOPPED"
    @Published var logTail: String = ""
    @Published var lastError: String?
    @Published var configSummary: String = "未检测到配置"

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var pollTimer: Timer?

    init() {
        refreshConfigSummary()
        Task { await loadOrCreateManager() }
    }

    deinit {
        if let obs = statusObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        pollTimer?.invalidate()
    }

    func loadOrCreateManager() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            if let existing = managers.first {
                manager = existing
            } else {
                let m = NETunnelProviderManager()
                let proto = NETunnelProviderProtocol()
                proto.providerBundleIdentifier = AppGroupPaths.tunnelBundleIdentifier
                proto.serverAddress = "OpenGNB"
                m.protocolConfiguration = proto
                m.localizedDescription = "GNB iOS PoC"
                m.isEnabled = true
                try await m.saveToPreferences()
                try await m.loadFromPreferences()
                manager = m
            }
            observeStatus()
            vpnStatus = manager?.connection.status ?? .disconnected
            startPolling()
        } catch {
            lastError = "Load VPN preference failed: \(error.localizedDescription)"
        }
    }

    func toggleTunnel() {
        lastError = nil
        guard let manager else {
            lastError = "VPN manager not ready"
            return
        }
        if vpnStatus == .connected || vpnStatus == .connecting {
            manager.connection.stopVPNTunnel()
        } else {
            do {
                try AppGroupPaths.ensureDirectoriesExist()
                _ = try GnbConfigParser.parseAndValidate(confDir: AppGroupPaths.confDirURL)
                try manager.connection.startVPNTunnel()
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    func syncFromDocumentsFolder() {
        lastError = nil
        let fm = FileManager.default
        guard let docsURL = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let srcConf = docsURL.appendingPathComponent("conf", isDirectory: true)
        guard fm.fileExists(atPath: srcConf.path) else {
            lastError = "请在「文件」App 或 Finder 共享目录中放入 conf/ 文件夹"
            return
        }
        do {
            try AppGroupPaths.ensureDirectoriesExist()
            let dstConf = AppGroupPaths.confDirURL
            if fm.fileExists(atPath: dstConf.path) {
                try fm.removeItem(at: dstConf)
            }
            try fm.copyItem(at: srcConf, to: dstConf)
            refreshConfigSummary()
        } catch {
            lastError = "同步 conf 失败: \(error.localizedDescription)"
        }
    }

    func refreshConfigSummary() {
        do {
            let cfg = try GnbConfigParser.parseAndValidate(confDir: AppGroupPaths.confDirURL)
            configSummary = "node=\(cfg.localNodeId) | ip=\(cfg.ipv4Address) | mtu=\(cfg.mtu) | routes=\(cfg.includedIPv4Routes.count)"
        } catch {
            configSummary = error.localizedDescription
        }
    }

    func sendRebind() {
        guard let session = manager?.connection as? NETunnelProviderSession,
              let data = GnbIPCCommand.rebind.rawValue.data(using: .utf8) else { return }
        try? session.sendProviderMessage(data) { _ in }
    }

    private func observeStatus() {
        if let obs = statusObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        guard let conn = manager?.connection else { return }
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: conn,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.vpnStatus = conn.status
                self.pollExtensionStatus()
            }
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollExtensionStatus()
                self?.refreshLogTail()
            }
        }
    }

    private func pollExtensionStatus() {
        guard vpnStatus == .connected,
              let session = manager?.connection as? NETunnelProviderSession,
              let data = GnbIPCCommand.status.rawValue.data(using: .utf8) else {
            statusSummary = statusLabel(vpnStatus)
            return
        }
        do {
            try session.sendProviderMessage(data) { [weak self] resp in
                guard let resp,
                      let payload = try? JSONDecoder().decode(GnbStatusPayload.self, from: resp) else { return }
                Task { @MainActor in
                    if payload.running {
                        self?.statusSummary = "RUNNING | node=\(payload.uuid ?? 0) | ip=\(payload.ip4 ?? "-") | peers=\(payload.peersOnline ?? 0)/\(payload.peersTotal ?? 0) | rx=\(payload.rxBytes ?? 0)B tx=\(payload.txBytes ?? 0)B"
                    } else {
                        self?.statusSummary = "STOPPED"
                    }
                }
            }
        } catch {
            statusSummary = statusLabel(vpnStatus)
        }
    }

    private func refreshLogTail() {
        guard let data = try? Data(contentsOf: AppGroupPaths.stdLogURL),
              let text = String(data: data, encoding: .utf8) else { return }
        let lines = text.components(separatedBy: .newlines).suffix(40)
        logTail = lines.joined(separator: "\n")
    }

    private func statusLabel(_ s: NEVPNStatus) -> String {
        switch s {
        case .invalid: return "INVALID"
        case .disconnected: return "DISCONNECTED"
        case .connecting: return "CONNECTING"
        case .connected: return "CONNECTED"
        case .reasserting: return "REASSERTING"
        case .disconnecting: return "DISCONNECTING"
        @unknown default: return "UNKNOWN"
        }
    }
}
