import Foundation
import NetworkExtension
import os.log

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let logger = Logger(subsystem: "club.mynet.gnb.tunnel", category: "PacketTunnel")
    private var flowBridge: PacketFlowBridge?
    private var pathObservation: NSKeyValueObservation?
    private var rebindWorkItem: DispatchWorkItem?
    private let controlQueue = DispatchQueue(label: "club.mynet.gnb.tunnel.control")

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        logger.info("startTunnel requested")

        do {
            try AppGroupPaths.ensureDirectoriesExist()
            let config = try GnbConfigParser.parseAndValidate(confDir: AppGroupPaths.confDirURL)

            let settings = buildNetworkSettings(from: config)
            setTunnelNetworkSettings(settings) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.logger.error("setTunnelNetworkSettings failed: \(error.localizedDescription, privacy: .public)")
                    completionHandler(error)
                    return
                }

                do {
                    let bridge = PacketFlowBridge(packetFlow: self.packetFlow)
                    let gnbTunFd = try bridge.start()
                    self.flowBridge = bridge

                    let rc = AppGroupPaths.confDirURL.path.withCString { confPath in
                        AppGroupPaths.runDirURL.path.withCString { runPath in
                            gnb_ios_start(confPath, runPath, gnbTunFd)
                        }
                    }

                    guard rc == 0 else {
                        bridge.stopSwiftEnd()
                        bridge.closeGnbEnd()
                        self.flowBridge = nil
                        let startErr = NSError(
                            domain: "club.mynet.gnb",
                            code: Int(rc),
                            userInfo: [NSLocalizedDescriptionKey: "gnb_ios_start failed with code \(rc)"]
                        )
                        self.logger.error("gnb_ios_start failed: \(rc)")
                        completionHandler(startErr)
                        return
                    }

                    self.observeDefaultPath()
                    self.logger.info("OpenGNB started (nodeId=\(config.localNodeId), ip=\(config.ipv4Address, privacy: .public), mtu=\(config.mtu))")
                    completionHandler(nil)
                } catch {
                    self.logger.error("PacketFlowBridge start failed: \(error.localizedDescription, privacy: .public)")
                    completionHandler(error)
                }
            }
        } catch {
            logger.error("Config validation failed: \(error.localizedDescription, privacy: .public)")
            completionHandler(error)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        logger.info("stopTunnel reason=\(reason.rawValue)")
        pathObservation?.invalidate()
        pathObservation = nil
        rebindWorkItem?.cancel()
        rebindWorkItem = nil

        controlQueue.async { [weak self] in
            guard let self else {
                completionHandler()
                return
            }
            // Close Swift end first so select(tun_fd) wakes up cleanly with EOF.
            self.flowBridge?.stopSwiftEnd()
            gnb_ios_stop()
            self.flowBridge?.closeGnbEnd()
            self.flowBridge = nil
            self.logger.info("OpenGNB stopped cleanly")
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let cmdStr = String(data: messageData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch GnbIPCCommand(rawValue: cmdStr) {
        case .status:
            var buf = [CChar](repeating: 0, count: 1024)
            let n = gnb_ios_get_status_json(&buf, buf.count)
            if n > 0 {
                completionHandler?(Data(bytes: buf, count: Int(n)))
            } else {
                completionHandler?("{\"running\":false}".data(using: .utf8))
            }
        case .rebind:
            scheduleSocketRebind(delay: 0.05)
            completionHandler?("{\"ok\":true}".data(using: .utf8))
        case nil:
            completionHandler?(nil)
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        logger.info("Device entering sleep")
        completionHandler()
    }

    override func wake() {
        logger.info("Device woke up, scheduling UDP socket rebind")
        scheduleSocketRebind(delay: 0.3)
    }

    // MARK: - Private Helpers
    // Loop safety: never set NEIPv6Settings here. Upstream maps overlay IPv6 onto
    // 64:ff9b::/96 (the well-known NAT64 prefix); routing it into the tunnel would
    // blackhole synthesized IPv4 access on NAT64 networks. IPv6 stays physical,
    // so address.conf IPv6 endpoints can never loop either.
    private func buildNetworkSettings(from config: GnbTunnelConfig) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: config.mtu)

        let ipv4 = NEIPv4Settings(addresses: [config.ipv4Address], subnetMasks: [config.ipv4SubnetMask])
        ipv4.includedRoutes = config.includedIPv4Routes.map {
            NEIPv4Route(destinationAddress: $0.destination, subnetMask: $0.subnetMask)
        }
        if !config.excludedIPv4Addresses.isEmpty {
            ipv4.excludedRoutes = config.excludedIPv4Addresses.map {
                NEIPv4Route(destinationAddress: $0, subnetMask: "255.255.255.255")
            }
        }
        settings.ipv4Settings = ipv4
        return settings
    }

    private func observeDefaultPath() {
        pathObservation?.invalidate()
        pathObservation = observe(\.defaultPath, options: [.old, .new]) { [weak self] _, change in
            guard let self else { return }
            guard let newPath = change.newValue ?? nil, newPath.status == .satisfied else { return }
            self.logger.info("defaultPath changed (expensive=\(newPath.isExpensive))")
            self.scheduleSocketRebind(delay: 0.4)
        }
    }

    private func scheduleSocketRebind(delay: TimeInterval) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.rebindWorkItem?.cancel()
            let item = DispatchWorkItem {
                if gnb_ios_is_running() == 1 {
                    _ = gnb_ios_rebind_sockets()
                }
            }
            self.rebindWorkItem = item
            self.controlQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }
}
