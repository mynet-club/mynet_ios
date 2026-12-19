import Foundation
@preconcurrency import NetworkExtension
import Combine

@MainActor
final class TunnelManager: NSObject, ObservableObject {
    @Published var vpnStatus: NEVPNStatus = .invalid
    @Published var status: GnbStatusPayload?
    @Published var lastError: String?
    @Published var managerReady: Bool = false

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private var loadingTask: Task<Void, Never>?

    override init() {
        super.init()
        #if targetEnvironment(simulator)
        lastError = "当前为模拟器环境，不支持 VPN 隧道，请使用真机连接"
        managerReady = false
        loadingTask = Task {}
        #else
        loadingTask = Task { await loadOrCreateManager() }
        #endif
        startPolling()
    }

    deinit {
        if let obs = statusObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        pollTimer?.invalidate()
    }

    private func loadOrCreateManager() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let existing = managers.first { m in
                (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == AppGroupPaths.tunnelBundleIdentifier
            } ?? managers.first
            let m = existing ?? NETunnelProviderManager()
            let existingProto = m.protocolConfiguration as? NETunnelProviderProtocol
            let needsSave = (existing == nil)
                || (existingProto?.providerBundleIdentifier != AppGroupPaths.tunnelBundleIdentifier)
                || (existingProto?.serverAddress != "MyNet")
                || (existingProto?.providerConfiguration == nil)
                || (m.localizedDescription != "MyNet")
                || (!m.isEnabled)
            if needsSave {
                let proto = existingProto ?? NETunnelProviderProtocol()
                proto.providerBundleIdentifier = AppGroupPaths.tunnelBundleIdentifier
                proto.serverAddress = "MyNet"
                if proto.providerConfiguration == nil {
                    proto.providerConfiguration = [:]
                }
                m.protocolConfiguration = proto
                m.localizedDescription = "MyNet"
                m.isEnabled = true
                try await m.saveToPreferences()
                try await m.loadFromPreferences()
            }
            self.manager = m
            self.managerReady = true
            observeStatus(connection: m.connection)
            self.vpnStatus = m.connection.status
        } catch {
            self.lastError = "加载 VPN 配置失败: \(error.localizedDescription)"
            self.managerReady = false
        }
    }

    private func waitForManager() async -> NETunnelProviderManager? {
        if let manager { return manager }
        if let loadingTask {
            await loadingTask.value
        }
        return manager
    }

    func start(mode: GnbRouteMode, confDir: URL, gateway: String) async throws {
        guard let manager = await waitForManager() else {
            throw NSError(domain: "club.mynet.gnb", code: -1, userInfo: [
                NSLocalizedDescriptionKey: lastError ?? "VPN 管理器尚未就绪，请稍后重试",
            ])
        }
        GnbStatusStore.clearLastError()
        lastError = nil

        let options: [String: NSObject] = [
            GnbTunnelOptions.confDir: confDir.path as NSString,
            GnbTunnelOptions.mode: mode.rawValue as NSString,
            GnbTunnelOptions.gateway: (gateway.isEmpty ? AgentBridge.defaultGateway : gateway) as NSString,
            GnbTunnelOptions.deviceName: "ios" as NSString,
        ]
        if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
            proto.providerConfiguration = options
        }
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        try manager.connection.startVPNTunnel(options: options)
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
    }

    func sendCommand(_ cmd: GnbIPCCommand) async -> Data? {
        guard let manager,
              let session = manager.connection as? NETunnelProviderSession,
              session.status == .connected else {
            return nil
        }
        let payload = Data(cmd.rawValue.utf8)
        return await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(payload) { response in
                    continuation.resume(returning: response)
                }
            } catch {
                continuation.resume(returning: nil)
            }
        }
    }

    func sendRebind() {
        Task { _ = await sendCommand(.rebind) }
    }

    func reloadDns() async -> [String: Any]? {
        if let data = await sendCommand(.dnsReload),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        return nil
    }

    func refreshCloudDns() async -> [String: Any]? {
        if let data = await sendCommand(.dnsRefresh),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        return nil
    }

    private func observeStatus(connection: NEVPNConnection) {
        if let obs = statusObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: connection,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.vpnStatus = connection.status
                self.refreshFromDisk()
                if connection.status == .disconnected || connection.status == .invalid {
                    let err = GnbStatusStore.readLastError()
                    if !err.isEmpty { self.lastError = err }
                }
            }
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshFromDisk()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func refreshFromDisk() {
        if let conn = manager?.connection {
            vpnStatus = conn.status
        }
        status = GnbStatusStore.readStatus()
    }
}
