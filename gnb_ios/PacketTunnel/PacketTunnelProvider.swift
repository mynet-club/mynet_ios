import Foundation
import NetworkExtension
import os

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let logger = Logger(subsystem: "club.mynet.gnb.tunnel", category: "PacketTunnel")
    private var flowBridge: PacketFlowBridge?
    private var pathObservation: NSKeyValueObservation?
    private var rebindWorkItem: DispatchWorkItem?
    private let controlQueue = DispatchQueue(label: "club.mynet.gnb.tunnel.control")
    private let statusQueue = DispatchQueue(label: "club.mynet.gnb.tunnel.status")
    private var statusTimer: DispatchSourceTimer?
    private var activeMode: GnbRouteMode = .rule
    private var startedAt: Int64 = 0
    private var smartDnsEnabled = false
    private var lastPathSignature: String?
    private var statusBuf = [CChar](repeating: 0, count: 2048)
    private var peersBuf = [CChar](repeating: 0, count: 128 * 1024)
    private var lastWrittenStatusData: Data?
    private var lastWrittenPeersData: Data?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        logger.info("startTunnel requested")
        gnb_ios_stop()

        do {
            try AppGroupPaths.ensureDirectoriesExist()
            GnbStatusStore.clearLastError()

            let agentState = AgentBridge.ensureStarted(
                homeDir: AppGroupPaths.homeURL,
                defaultGateway: (options?[GnbTunnelOptions.gateway] as? String) ?? AgentBridge.defaultGateway,
                deviceName: (options?[GnbTunnelOptions.deviceName] as? String) ?? "ios"
            )
            if (agentState["ok"] as? Bool) != true {
                logger.error("agent start warning: \(String(describing: agentState["error"]), privacy: .public)")
            }
            _ = AgentBridge.dnsInit(homeDir: AppGroupPaths.homeURL.path)

            let confDir: URL
            if let raw = options?[GnbTunnelOptions.confDir] as? String, !raw.isEmpty {
                confDir = URL(fileURLWithPath: raw, isDirectory: true)
            } else {
                confDir = AppGroupPaths.confDirURL
            }
            let modeOverride = (options?[GnbTunnelOptions.mode] as? String).map { GnbRouteMode.from($0) }
            let spec = try GnbConfigParser.parseAndValidate(confDir: confDir, modeOverride: modeOverride)
            activeMode = spec.routeMode
            try? FileManager.default.removeItem(at: AppGroupPaths.peersJSONURL)
            GnbStatusStore.writeStatus(GnbStatusPayload(
                running: false,
                uuid: nil,
                ip4: nil,
                peersOnline: nil,
                peersTotal: nil,
                rxBytes: nil,
                txBytes: nil,
                startedAt: nil,
                mode: activeMode.rawValue,
                proxyEnabled: nil,
                proxyClient: nil,
                smartDns: nil
            ))

            let region = SplitRoutingHelper.detectRegion()
            let settings = buildNetworkSettings(from: spec, region: region)

            setTunnelNetworkSettings(settings) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.logger.error("setTunnelNetworkSettings failed: \(error.localizedDescription, privacy: .public)")
                    self.failStart(error, completionHandler)
                    return
                }

                do {
                    let bridge = PacketFlowBridge(packetFlow: self.packetFlow)
                    let gnbTunFd = try bridge.start()
                    self.flowBridge = bridge

                    let useSmartDns = (spec.routeMode == .bypassLan)
                    let overseasDns = spec.dnsServers.first ?? "1.1.1.1"
                    self.smartDnsEnabled = useSmartDns
                    overseasDns.withCString { dnsPtr in
                        gnb_ios_set_smart_dns(useSmartDns ? 1 : 0, dnsPtr)
                    }

                    let rc = confDir.path.withCString { confPath in
                        AppGroupPaths.runDirURL.path.withCString { runPath in
                            gnb_ios_start(confPath, runPath, gnbTunFd)
                        }
                    }
                    guard rc == 0 else {
                        bridge.stopSwiftEnd()
                        bridge.closeGnbEnd()
                        self.flowBridge = nil
                        let err = NSError(
                            domain: "club.mynet.gnb",
                            code: Int(rc),
                            userInfo: [NSLocalizedDescriptionKey: "gnb_ios_start failed with code \(rc)"]
                        )
                        self.logger.error("gnb_ios_start failed: \(rc)")
                        self.failStart(err, completionHandler)
                        return
                    }

                    self.startedAt = Int64(Date().timeIntervalSince1970)
                    self.observeDefaultPath()
                    self.startStatusReporter(spec: spec, confDir: confDir)
                    self.logger.info("OpenGNB started (nodeId=\(spec.nodeId), mode=\(spec.routeMode.rawValue, privacy: .public), ip=\(spec.localIpv4, privacy: .public), configuredMtu=\(spec.mtu), effectiveMtu=\(Self.tunnelMTU(spec.mtu)))")
                    completionHandler(nil)
                } catch {
                    self.logger.error("PacketFlowBridge start failed: \(error.localizedDescription, privacy: .public)")
                    self.failStart(error, completionHandler)
                }
            }
        } catch {
            logger.error("Config validation failed: \(error.localizedDescription, privacy: .public)")
            failStart(error, completionHandler)
        }
    }

    private func failStart(_ error: Error, _ completionHandler: @escaping (Error?) -> Void) {
        GnbStatusStore.writeLastError(error.localizedDescription)
        AgentBridge.updateVpnStats(running: false, localIp: "", peersOnline: 0, peersTotal: 0, rx: 0, tx: 0)
        AgentBridge.stop()
        completionHandler(error)
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        logger.info("stopTunnel reason=\(reason.rawValue)")
        pathObservation?.invalidate()
        pathObservation = nil
        rebindWorkItem?.cancel()
        rebindWorkItem = nil
        statusTimer?.cancel()
        statusTimer = nil

        controlQueue.async { [weak self] in
            guard let self else {
                completionHandler()
                return
            }
            self.flowBridge?.stopSwiftEnd()
            gnb_ios_stop()
            self.flowBridge?.closeGnbEnd()
            self.flowBridge = nil
            self.startedAt = 0
            AgentBridge.updateVpnStats(running: false, localIp: "", peersOnline: 0, peersTotal: 0, rx: 0, tx: 0)
            AgentBridge.stop()
            GnbStatusStore.writeStatus(GnbStatusPayload(
                running: false,
                uuid: nil,
                ip4: nil,
                peersOnline: nil,
                peersTotal: nil,
                rxBytes: nil,
                txBytes: nil,
                startedAt: nil,
                mode: self.activeMode.rawValue,
                proxyEnabled: nil,
                proxyClient: nil,
                smartDns: nil
            ))
            self.logger.info("OpenGNB stopped cleanly")
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let cmdStr = String(data: messageData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch GnbIPCCommand(rawValue: cmdStr) {
        case .status:
            completionHandler?(currentStatusData())
        case .peers:
            completionHandler?(currentPeersData())
        case .rebind:
            scheduleSocketRebind(delay: 0.05)
            completionHandler?("{\"ok\":true}".data(using: .utf8))
        case .dnsReload:
            DispatchQueue.global(qos: .utility).async {
                let resp = AgentBridge.dnsReload()
                let data = try? JSONSerialization.data(withJSONObject: resp, options: [])
                completionHandler?(data)
            }
        case .dnsRefresh:
            DispatchQueue.global(qos: .utility).async {
                let resp = AgentBridge.dnsRefreshBaseline()
                let data = try? JSONSerialization.data(withJSONObject: resp, options: [])
                completionHandler?(data)
            }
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

    // MARK: - Status reporter

    private func startStatusReporter(spec: GnbTunSpec, confDir: URL) {
        statusTimer?.cancel()
        statusQueue.async { [weak self] in
            self?.lastWrittenStatusData = nil
            self?.lastWrittenPeersData = nil
        }
        let timer = DispatchSource.makeTimerSource(queue: statusQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            autoreleasepool {
                let status = self.currentStatusPayload(useSharedBuffer: true)
                #if DEBUG
                self.logger.debug("Tunnel budget remaining=\(os_proc_available_memory() / 1024, privacy: .public) KiB rx=\(status.rxBytes ?? 0, privacy: .public) tx=\(status.txBytes ?? 0, privacy: .public)")
                #endif
                if let encoded = try? JSONEncoder().encode(status), encoded != self.lastWrittenStatusData {
                    self.lastWrittenStatusData = encoded
                    try? encoded.write(to: AppGroupPaths.statusJSONURL, options: .atomic)
                }
                if let peersData = self.currentPeersData(useSharedBuffer: true), peersData != self.lastWrittenPeersData {
                    self.lastWrittenPeersData = peersData
                    try? peersData.write(to: AppGroupPaths.peersJSONURL, options: .atomic)
                }
                if status.running {
                    AgentBridge.updateVpnStats(
                        running: true,
                        localIp: status.ip4 ?? "",
                        peersOnline: Int(status.peersOnline ?? 0),
                        peersTotal: Int(status.peersTotal ?? 0),
                        rx: Int64(status.rxBytes ?? 0),
                        tx: Int64(status.txBytes ?? 0)
                    )
                }
            }
        }
        statusTimer = timer
        timer.resume()
        _ = confDir
    }

    private func currentStatusPayload(useSharedBuffer: Bool = false) -> GnbStatusPayload {
        var status = GnbStatusPayload(
            running: false,
            uuid: nil,
            ip4: nil,
            peersOnline: nil,
            peersTotal: nil,
            rxBytes: nil,
            txBytes: nil,
            startedAt: nil,
            mode: activeMode.rawValue,
            proxyEnabled: nil,
            proxyClient: nil,
            smartDns: smartDnsEnabled
        )
        let n: Int32
        let rawData: Data?
        if useSharedBuffer {
            n = statusBuf.withUnsafeMutableBufferPointer { ptr in
                gnb_ios_get_status_json(ptr.baseAddress, ptr.count)
            }
            rawData = n > 0 ? statusBuf.withUnsafeBytes { Data($0.prefix(Int(n))) } : nil
        } else {
            var buf = [CChar](repeating: 0, count: 2048)
            n = gnb_ios_get_status_json(&buf, buf.count)
            rawData = n > 0 ? Data(bytes: buf, count: Int(n)) : nil
        }
        if let rawData,
           let decoded = try? JSONDecoder().decode(GnbStatusPayload.self, from: rawData) {
            status = decoded
            status.startedAt = startedAt > 0 ? startedAt : nil
            status.mode = activeMode.rawValue
            status.smartDns = smartDnsEnabled
        }
        return status
    }

    private func currentStatusData() -> Data {
        let status = currentStatusPayload()
        return (try? JSONEncoder().encode(status)) ?? Data("{\"running\":false}".utf8)
    }

    private func currentPeersData(useSharedBuffer: Bool = false) -> Data? {
        if useSharedBuffer {
            let n = peersBuf.withUnsafeMutableBufferPointer { ptr in
                gnb_ios_get_peers_json(ptr.baseAddress, ptr.count)
            }
            if n > 0 {
                return peersBuf.withUnsafeBytes { Data($0.prefix(Int(n))) }
            }
            return Data("[]".utf8)
        }
        let capacity = 128 * 1024
        var buf = [CChar](repeating: 0, count: capacity)
        let n = gnb_ios_get_peers_json(&buf, buf.count)
        if n > 0 {
            return Data(bytes: buf, count: Int(n))
        }
        return Data("[]".utf8)
    }

    // MARK: - Network settings

    // A second GNB hop over a 1400-byte tunnel leaves 1344 bytes for IPv4
    // (56 bytes of outer headers). Reserve another 20 for IPv6 transport.
    private static func tunnelMTU(_ configured: Int) -> Int {
        min(configured, 1324)
    }

    private func buildNetworkSettings(from spec: GnbTunSpec, region: String) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: Self.tunnelMTU(spec.mtu))

        let ipv4 = NEIPv4Settings(addresses: [spec.localIpv4], subnetMasks: [spec.ipv4SubnetMask])
        var included: [NEIPv4Route] = []
        var excluded: [NEIPv4Route] = []
        let staticEndpoints = Set(spec.excludedIPv4Addresses)

        func addIncluded(_ network: String, _ prefix: Int) {
            included.append(NEIPv4Route(destinationAddress: network, subnetMask: GnbIPv4.prefixToMask(prefix)))
        }
        func addExcluded(_ network: String, _ prefix: Int) {
            excluded.append(NEIPv4Route(destinationAddress: network, subnetMask: GnbIPv4.prefixToMask(prefix)))
        }

        switch spec.routeMode {
        case .rule:
            for r in spec.routes {
                included.append(NEIPv4Route(destinationAddress: r.destination, subnetMask: r.subnetMask))
            }
            for ip in staticEndpoints {
                addExcluded(ip, 32)
            }
        case .bypassLan:
            addIncluded("0.0.0.0", 0)
            let lanCidrs: [(String, Int)] = [
                ("10.0.0.0", 8),
                ("172.16.0.0", 12),
                ("192.168.0.0", 16),
                ("100.64.0.0", 10),
                ("169.254.0.0", 16),
                // iOS rejects loopback destinations in NEIPv4Route, unlike Android/macOS.
                ("224.0.0.0", 4),
                ("255.255.255.255", 32),
            ]
            for (net, prefix) in lanCidrs where staticEndpoints.contains(net) == false {
                addExcluded(net, prefix)
            }
            for (net, prefix) in SplitRoutingHelper.loadBypassCidrs(region: region) {
                addExcluded(net, prefix)
            }
            // GNB relay/index endpoints must stay on the physical interface.
            for ip in staticEndpoints {
                addExcluded(ip, 32)
            }
            for r in spec.routes {
                included.append(NEIPv4Route(destinationAddress: r.destination, subnetMask: r.subnetMask))
            }
            addIncluded("198.18.0.53", 32)
            for dns in spec.dnsServers where GnbIPv4.isValid(dns) {
                addIncluded(dns, 32)
            }
        case .global:
            addIncluded("0.0.0.0", 0)
            for ip in staticEndpoints {
                addExcluded(ip, 32)
            }
        }

        ipv4.includedRoutes = included
        ipv4.excludedRoutes = excluded
        settings.ipv4Settings = ipv4

        if spec.routeMode == .bypassLan {
            settings.dnsSettings = NEDNSSettings(servers: ["198.18.0.53"])
        } else if !spec.dnsServers.isEmpty {
            settings.dnsSettings = NEDNSSettings(servers: spec.dnsServers)
        }
        return settings
    }

    private static func pathSignature(_ path: NWPath?) -> String {
        guard let path else { return "nil" }
        return "\(path.status.rawValue)-\(path.isExpensive)-\(path.isConstrained)-\(path.description)"
    }

    private func observeDefaultPath() {
        pathObservation?.invalidate()
        lastPathSignature = Self.pathSignature(defaultPath)
        pathObservation = observe(\.defaultPath, options: [.old, .new]) { [weak self] _, change in
            guard let self else { return }
            let newPath = change.newValue ?? nil
            let sig = Self.pathSignature(newPath)
            let prevSig = self.lastPathSignature
            self.lastPathSignature = sig
            guard let newPath, newPath.status == .satisfied else { return }
            // Ignore initial KVO emission or redundant updates right after start.
            let uptime = Int64(Date().timeIntervalSince1970) - self.startedAt
            if uptime < 3 || sig == prevSig {
                return
            }
            self.logger.info("defaultPath changed (\(prevSig ?? "nil", privacy: .public) -> \(sig, privacy: .public))")
            self.scheduleSocketRebind(delay: 0.4)
        }
    }

    private func scheduleSocketRebind(delay: TimeInterval) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.rebindWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                if gnb_ios_is_running() == 1 {
                    let rebound = gnb_ios_rebind_sockets()
                    self?.logger.info("gnb_ios_rebind_sockets completed: rebound=\(rebound)")
                }
            }
            self.rebindWorkItem = item
            self.controlQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }
}
