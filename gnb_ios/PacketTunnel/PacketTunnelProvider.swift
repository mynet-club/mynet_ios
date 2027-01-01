import Foundation
import Darwin
import Network
import NetworkExtension
import os

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let logger = Logger(subsystem: "club.mynet.gnb.tunnel", category: "PacketTunnel")
    private var flowBridge: PacketFlowBridge?
    private var pathMonitor: NWPathMonitor?
    private var lastPhysicalSignature: String?
    private var rebindWorkItem: DispatchWorkItem?
    private var lease = CellularLease()
    private var recovery: CellularRecovery?
    private var pathRecovery: DispatchWorkItem?
    private let controlQueue = DispatchQueue(label: "club.mynet.gnb.tunnel.control")
    private let statusQueue = DispatchQueue(label: "club.mynet.gnb.tunnel.status")
    private var agentGeneration: Int64 = 0
    private var statusTimer: DispatchSourceTimer?
    private var activeMode: GnbRouteMode = .rule
    private var activeSpec: GnbTunSpec?
    private var activeRegion: String = "cn"
    private var activeConfDir: URL?
    private var activeTunFd: Int32 = -1
    private var isRebinding = false
    private var pendingRebind = false
    private var isStopping = false
    private var startedAt: Int64 = 0
    private var smartDnsEnabled = false
    private var statusBuf = [CChar](repeating: 0, count: 2048)
    private var peersBuf = [CChar](repeating: 0, count: 128 * 1024)
    private var lastWrittenStatusData: Data?
    private var lastWrittenPeersData: Data?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        logger.info("startTunnel requested, MyNet build \(ReleaseBuild.id, privacy: .public)")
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
            let session = AgentBridge.getState()

            let confDir: URL
            if let raw = options?[GnbTunnelOptions.confDir] as? String, !raw.isEmpty {
                confDir = URL(fileURLWithPath: raw, isDirectory: true)
            } else {
                confDir = AppGroupPaths.confDirURL
            }
            let modeOverride = (options?[GnbTunnelOptions.mode] as? String).map { GnbRouteMode.from($0) }
            let spec = try GnbConfigParser.parseAndValidate(confDir: confDir, modeOverride: modeOverride)
            // Capture once, before any asynchronous tunnel setup. A timer from
            // this tunnel must never report against a replacement account.
            let generation = session.nodeId == String(spec.nodeId) ? session.generation : 0
            agentGeneration = generation
            // Upgrade only the stock local toggle, never an administrator policy.
            if generation != 0 && session.confDir == confDir.path {
                let marker = confDir.appendingPathComponent("probe.enabled")
                if (try? Data(contentsOf: marker)) == Data("probe-v1\n".utf8) {
                    try Data("probe-v1+native\n".utf8).write(to: marker, options: .atomic)
                }
            }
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
                            spec.startupExits.map { $0.id }.withUnsafeBufferPointer { exits in
                                gnb_ios_start(confPath, runPath, gnbTunFd, exits.baseAddress, exits.count)
                            }
                        }
                    }
                    guard rc == 0 else {
                        bridge.stopSwiftEnd()
                        bridge.closeGnbEnd()
                        self.flowBridge = nil
                        let err = NSError(
                            domain: "club.mynet.gnb",
                            code: Int(rc),
                            userInfo: [NSLocalizedDescriptionKey: rc == -6 ? "受管连接未就绪，请检查授权及连接状态" : "gnb_ios_start failed with code \(rc)"]
                        )
                        self.logger.error("gnb_ios_start failed: \(rc)")
                        self.failStart(err, completionHandler)
                        return
                    }

                    self.controlQueue.sync {
                        self.isStopping = false
                        self.isRebinding = false
                        self.pendingRebind = false
                        self.lastPhysicalSignature = nil
                        self.activeSpec = spec
                        self.activeRegion = region
                        self.activeConfDir = confDir
                        self.activeTunFd = gnbTunFd
                    }
                    self.startedAt = Int64(Date().timeIntervalSince1970)
                    self.startPathMonitor()
                    self.startStatusReporter(generation: generation, exits: spec.startupExits)
                    self.appendTunnelLog("started nodeId=\(spec.nodeId) mode=\(spec.routeMode.rawValue) mtu=\(Self.tunnelMTU(spec.mtu))")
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
        AgentBridge.updateVpnStats(generation: self.agentGeneration, running: false, localIp: "", peersOnline: 0, peersTotal: 0, rx: 0, tx: 0)
        AgentBridge.stop()
        completionHandler(error)
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        logger.info("stopTunnel reason=\(reason.rawValue)")
        appendTunnelLog("stop reason=\(reason.rawValue)")
        statusTimer?.cancel()
        statusTimer = nil
        // Drain an in-flight reporter before publishing the stopped state.
        statusQueue.sync {}

        controlQueue.async { [weak self] in
            guard let self else {
                completionHandler()
                return
            }
            self.isStopping = true
            self.pendingRebind = false
            self.pathMonitor?.cancel()
            self.pathMonitor = nil
            self.recovery = nil
            self.lease = CellularLease()
            self.lastPhysicalSignature = nil
            self.rebindWorkItem?.cancel()
            self.rebindWorkItem = nil
            self.pathRecovery?.cancel()
            self.pathRecovery = nil
            self.activeTunFd = -1
            self.activeSpec = nil
            self.activeConfDir = nil
            self.flowBridge?.stopSwiftEnd()
            gnb_ios_stop()
            self.flowBridge?.closeGnbEnd()
            self.flowBridge = nil
            self.startedAt = 0
            AgentBridge.updateVpnStats(generation: self.agentGeneration, running: false, localIp: "", peersOnline: 0, peersTotal: 0, rx: 0, tx: 0)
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

    private func startStatusReporter(generation: Int64, exits: [StartupExit]) {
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
                self.controlQueue.async { [weak self] in
                    guard let self, self.agentGeneration == generation else { return }
                    guard !self.isStopping else { return }
                    guard gnb_ios_utc_healthy() != 0 else {
                        self.isStopping = true
                        gnb_ios_stop()
                        self.cancelTunnelWithError(NSError(domain: "MyNet.UTC", code: -6,
                            userInfo: [NSLocalizedDescriptionKey: "受管连接已失效，请重新连接"]))
                        return
                    }
                    self.checkHandoffPath()
                }
                var status = self.currentStatusPayload(useSharedBuffer: true)
                status.waitingForReply = self.flowBridge?.snapshot().waitingForReply(at: ProcessInfo.processInfo.systemUptime)
                status.defaultExits = exits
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
                        generation: generation, running: true,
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
            if status.running {
                let control = AgentBridge.getState()
                if control.started, control.generation == agentGeneration,
                   let uuid = status.uuid, String(uuid) == control.nodeId {
                    status.controlSample = Date().timeIntervalSince1970
                    status.controlHeartbeat = control.heartbeatOk
                    status.controlLastBeat = control.lastHeartbeatAt
                    status.controlWS = control.wsConnected
                    status.controlTimeout = !control.heartbeatOk && control.lastError.hasPrefix("heartbeat:") &&
                        (control.lastError.contains("timeout") || control.lastError.contains("deadline exceeded"))
                }
            }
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

    // NWPath can stay satisfied with the same pdp_ip interface across a
    // carrier lease change. Keep the address in memory only.
    private static func cellularIPv4(_ path: Network.NWPath) -> UInt32? {
        guard path.status == .satisfied, path.usesInterfaceType(.cellular),
              !path.usesInterfaceType(.wifi),
              let name = path.availableInterfaces.first(where: { $0.type == .cellular })?.name else { return nil }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let iface = cursor?.pointee {
            cursor = iface.ifa_next
            guard let addr = iface.ifa_addr, addr.pointee.sa_family == AF_INET,
                  String(cString: iface.ifa_name) == name else { continue }
            return addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        }
        return nil
    }

    private func checkHandoffPath() {
        guard !isStopping, !isRebinding, rebindWorkItem == nil,
              let path = pathMonitor?.currentPath, path.status == .satisfied,
              path.usesInterfaceType(.cellular) || path.usesInterfaceType(.wifi),
              Self.physicalInterfaceSignature(for: path) == lastPhysicalSignature else { return }
        if !path.usesInterfaceType(.wifi), lease.changed(to: Self.cellularIPv4(path)) {
            appendTunnelLog("cellular IPv4 changed, refreshing path")
            scheduleSocketRebind(delay: 0.3, checkPath: true)
            return
        }
        guard let bridge = flowBridge,
              recovery?.sample(now: ProcessInfo.processInfo.systemUptime, progress: bridge.snapshot()) == true else { return }
        recovery = nil
        refreshSockets("unanswered handoff requests")
    }

    private func refreshSockets(_ reason: String) {
        let rc = gnb_ios_rebind_sockets()
        appendTunnelLog("path recovery: \(reason), socket rebind=\(rc)")
        if rc == 1 {
            MynetAgentNetworkRebound(agentGeneration)
        } else {
            cancelTunnelWithError(NSError(domain: "GnbSocketRecovery", code: Int(rc)))
        }
    }

    private static func physicalInterfaceSignature(for path: Network.NWPath) -> String {
        guard path.status == .satisfied else {
            return "unsatisfied"
        }
        // NWPath may list en0 before association and list each interface
        // twice (IPv4/IPv6). Rebind only when the active bearer changes.
        let physical = path.availableInterfaces.filter {
            $0.type == .cellular || $0.type == .wifi || $0.type == .wiredEthernet
        }
        let active = physical.filter { path.usesInterfaceType($0.type) }
        let names = Set((active.isEmpty ? physical : active).map { "\($0.type):\($0.name)" })
        return "\(names.sorted().joined(separator: ","))|v4=\(path.supportsIPv4)|v6=\(path.supportsIPv6)"
    }

    private func startPathMonitor() {
        controlQueue.async { [weak self] in
            guard let self, !self.isStopping else { return }
            self.pathMonitor?.cancel()
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self, !self.isStopping else { return }
                let sig = Self.physicalInterfaceSignature(for: path)
                let prev = self.lastPhysicalSignature
                self.lastPhysicalSignature = sig
                guard sig != prev else { return }
                self.lease = CellularLease(address: Self.cellularIPv4(path))
                self.recovery = nil
                self.rebindWorkItem?.cancel()
                self.rebindWorkItem = nil
                if prev == nil {
                    self.appendTunnelLog("path initial: \(sig)")
                    return
                }
                self.pathRecovery?.cancel()
                self.pathRecovery = nil
                self.logger.info("physical path changed: \(prev ?? "nil", privacy: .public) -> \(sig, privacy: .public)")
                self.appendTunnelLog("path changed: \(prev ?? "nil") -> \(sig)")
                guard path.status == .satisfied else { return }
                self.scheduleSocketRebind(delay: 0.6, checkPath: true)
            }
            self.pathMonitor = monitor
            monitor.start(queue: self.controlQueue)
        }
    }

    private func scheduleSocketRebind(delay: TimeInterval, checkPath: Bool = false) {
        controlQueue.async { [weak self] in
            guard let self, !self.isStopping else { return }
            self.rebindWorkItem?.cancel()
            self.recovery = nil
            self.pathRecovery?.cancel()
            self.pathRecovery = nil
            let item = DispatchWorkItem { [weak self] in
                self?.rebindWorkItem = nil
                self?.performTunnelRebind(checkPath: checkPath)
            }
            self.rebindWorkItem = item
            self.controlQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    /// Must run on `controlQueue`.
    /// Re-applies NEPacketTunnelNetworkSettings so iOS re-attaches utun routes,
    /// excludedRoutes, and DNS to the new physical interface (Wi-Fi <-> 5G),
    /// then restarts gnb_core with fresh UDP sockets on the new interface.
    private func performTunnelRebind(checkPath: Bool) {
        guard !isStopping else { return }
        if isRebinding {
            pendingRebind = true
            return
        }
        guard let spec = activeSpec, let confDir = activeConfDir, activeTunFd >= 0 else {
            return
        }
        let signature = lastPhysicalSignature
        isRebinding = true
        pendingRebind = false
        reasserting = true
        appendTunnelLog("rebind begin: stopping gnb_core + refreshing tunnel settings")
        logger.info("rebind begin: stopping gnb_core + refreshing tunnel settings")

        gnb_ios_stop_for_rebind()
        appendTunnelLog("rebind stopped, applying settings")

        let settings = buildNetworkSettings(from: spec, region: activeRegion)
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            self.controlQueue.async { [weak self] in
                guard let self else { return }
                if self.isStopping || self.activeTunFd < 0 {
                    self.isRebinding = false
                    self.reasserting = false
                    return
                }
                if let error {
                    self.logger.error("rebind setTunnelNetworkSettings failed: \(error.localizedDescription, privacy: .public)")
                    self.appendTunnelLog("rebind setTunnelNetworkSettings error: \(error.localizedDescription)")
                    self.isRebinding = false
                    self.cancelTunnelWithError(error)
                    return
                }
                self.appendTunnelLog("rebind settings returned, starting core")
                let rc = confDir.path.withCString { confPath in
                    AppGroupPaths.runDirURL.path.withCString { runPath in
                        spec.startupExits.map { $0.id }.withUnsafeBufferPointer { exits in
                            gnb_ios_start(confPath, runPath, self.activeTunFd, exits.baseAddress, exits.count)
                        }
                    }
                }
                self.reasserting = false
                self.isRebinding = false
                if rc == 0 {
                    MynetAgentNetworkRebound(self.agentGeneration)
                }
                self.logger.info("rebind completed: settingsOk=\(error == nil) gnb_ios_start=\(rc)")
                self.appendTunnelLog("rebind done: settingsOk=\(error == nil) gnb_ios_start=\(rc)")
                if rc != 0 {
                    self.cancelTunnelWithError(NSError(domain: "GnbRebind", code: Int(rc)))
                    return
                }
                if self.pendingRebind {
                    self.pendingRebind = false
                    self.scheduleSocketRebind(delay: 0.6, checkPath: true)
                } else if checkPath, let signature,
                          signature == self.lastPhysicalSignature {
                    self.checkReboundPath(signature)
                }
            }
        }
    }

    // A satisfied NWPath can precede usable UDP on the new bearer. If the
    // first signed PING was lost, waiting for the ordinary heartbeat takes
    // 37s. Reopen once, keeping the tunnel and its route settings in place.
    private func checkReboundPath(_ signature: String) {
        pathRecovery?.cancel()
        if let bridge = flowBridge {
            recovery = CellularRecovery(now: ProcessInfo.processInfo.systemUptime, progress: bridge.snapshot())
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopping, !self.isRebinding,
                  self.lastPhysicalSignature == signature,
                  self.pathMonitor?.currentPath.status == .satisfied else { return }
            self.pathRecovery = nil
            let status = self.currentStatusPayload()
            guard status.running, status.peersOnline == 0, status.rxBytes == 0,
                  let total = status.peersTotal, total > 0 else { return }
            self.refreshSockets("no peer response")
            self.recovery = nil
        }
        pathRecovery = item
        controlQueue.asyncAfter(deadline: .now() + 4, execute: item)
    }

    private func appendTunnelLog(_ message: String) {
        let formatter = ISO8601DateFormatter()
        let line = "[\(formatter.string(from: Date()))] [iOS-Tunnel] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = AppGroupPaths.stdLogURL
        if FileManager.default.fileExists(atPath: url.path),
           let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
