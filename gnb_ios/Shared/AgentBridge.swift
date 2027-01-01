import Foundation

struct AgentStateSnapshot {
    var generation: Int64 = 0
    var started = false
    var gateway = ""
    var wsConnected = false
    var loggedIn = false
    var email = ""
    var tenantId = ""
    var nodeId = ""
    var confDir = ""
    var heartbeatOk = false
    var lastHeartbeatAt: TimeInterval = 0
    var observedIp = ""
    var bundleRevision: Int = 0
    var lastError = ""

    init() {}

    init(raw: [String: Any]) {
        started = (raw["started"] as? Bool) ?? false
        gateway = (raw["gateway"] as? String) ?? ""
        wsConnected = (raw["ws_connected"] as? Bool) ?? false
        loggedIn = (raw["logged_in"] as? Bool) ?? false
        email = (raw["email"] as? String) ?? ""
        tenantId = (raw["tenant_id"] as? String) ?? ""
        generation = (raw["generation"] as? NSNumber)?.int64Value ?? 0
        nodeId = (raw["node_id"] as? String) ?? ""
        confDir = (raw["conf_dir"] as? String) ?? ""
        heartbeatOk = (raw["heartbeat_ok"] as? Bool) ?? false
        lastHeartbeatAt = (raw["last_heartbeat_at"] as? NSNumber)?.doubleValue ?? 0
        observedIp = (raw["observed_ip"] as? String) ?? ""
        bundleRevision = (raw["bundle_revision"] as? NSNumber)?.intValue ?? 0
        lastError = (raw["last_error"] as? String) ?? ""
    }
}

enum AgentBridge {
    static let defaultGateway = "wss://gw.mynet.club/v1/node/connect"

    private static let callLock = NSLock()
    private static let startLock = NSLock()
    private static var started = false

    static func parseObject(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    static func parseAny(_ json: String) -> Any? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func callString(_ fn: () -> UnsafeMutablePointer<CChar>?) -> String {
        callLock.lock()
        defer { callLock.unlock() }
        guard let ptr = fn() else { return "{}" }
        let s = String(cString: ptr)
        MynetFreeString(ptr)
        return s
    }

    private static func withMutableCString<T>(_ s: String, _ body: (UnsafeMutablePointer<CChar>?) -> T) -> T {
        s.withCString { body(UnsafeMutablePointer(mutating: $0)) }
    }

    static func start(homeDir: String, defaultGateway: String, deviceName: String) -> [String: Any] {
        let json = callString {
            withMutableCString(homeDir) { h in
                withMutableCString(defaultGateway) { g in
                    withMutableCString(deviceName) { d in
                        MynetAgentStart(h, g, d)
                    }
                }
            }
        }
        return parseObject(json)
    }

    static func ensureStarted(homeDir: URL = AppGroupPaths.homeURL,
                              defaultGateway: String = AgentBridge.defaultGateway,
                              deviceName: String = "ios") -> [String: Any] {
        startLock.lock()
        defer { startLock.unlock() }
        if started { return getStateRaw() }
        let resp = start(homeDir: homeDir.path, defaultGateway: defaultGateway, deviceName: deviceName)
        started = (resp["ok"] as? Bool) == true
        return resp
    }

    static func stop() {
        startLock.lock()
        defer { startLock.unlock() }
        stopRaw()
        started = false
    }

    private static func stopRaw() {
        callLock.lock()
        MynetAgentStop()
        callLock.unlock()
    }

    static func getStateRaw() -> [String: Any] {
        parseObject(callString { MynetAgentGetState() })
    }

    static func getState() -> AgentStateSnapshot {
        AgentStateSnapshot(raw: getStateRaw())
    }

    static func setGateway(_ gateway: String) -> [String: Any] {
        parseObject(callString {
            withMutableCString(gateway) { g in MynetAgentSetGateway(g) }
        })
    }

    static func login(email: String, password: String, tenant: String = "") -> [String: Any] {
        parseObject(callString {
            withMutableCString(email) { e in
                withMutableCString(password) { p in
                    withMutableCString(tenant) { t in
                        MynetAgentLogin(e, p, t)
                    }
                }
            }
        })
    }

    static func logout() -> [String: Any] {
        parseObject(callString { MynetAgentLogout() })
    }

    static func listNodes() -> [String: Any] {
        parseObject(callString { MynetAgentListNodes() })
    }

    static func claimNode(_ nodeId: String) -> [String: Any] {
        parseObject(callString {
            withMutableCString(nodeId) { n in MynetAgentClaimNode(n) }
        })
    }

    static func claimProbe(_ raw: String) -> [String: Any] {
        parseObject(callString {
            withMutableCString(raw) { r in MynetAgentClaimProbe(r) }
        })
    }

    enum ClaimMode { case new, reuse, rebuild }

    static func claimToken(_ raw: String, mode: ClaimMode) -> [String: Any] {
        parseObject(callString {
            withMutableCString(raw) { r in
                switch mode {
                case .new: return MynetAgentClaimToken(r)
                case .reuse: return MynetAgentClaimTokenReuse(r)
                case .rebuild: return MynetAgentClaimTokenForce(r)
                }
            }
        })
    }

    static func syncBundle(force: Bool) -> [String: Any] {
        parseObject(callString {
            MynetAgentSyncBundle(force ? 1 : 0)
        })
    }

    static func updateVpnStats(generation: Int64, running: Bool, localIp: String, peersOnline: Int, peersTotal: Int, rx: Int64, tx: Int64) {
        callLock.lock()
        withMutableCString(localIp) { ip in
            MynetAgentUpdateVpnStatsV2(generation, running ? 1 : 0, ip, Int32(peersOnline), Int32(peersTotal), rx, tx)
        }
        callLock.unlock()
    }

    static func dnsInit(homeDir: String = AppGroupPaths.homeURL.path) -> [String: Any] {
        parseObject(callString {
            withMutableCString(homeDir) { h in MynetDnsInit(h) }
        })
    }

    static func dnsReload() -> [String: Any] {
        parseObject(callString { MynetDnsReload() })
    }

    static func dnsRefreshBaseline() -> [String: Any] {
        parseObject(callString { MynetDnsRefreshBaseline() })
    }

    static func effectiveConfDir(agentConfDir: String) -> URL {
        let trimmed = agentConfDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let url = URL(fileURLWithPath: trimmed, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("node.conf").path) {
                return url
            }
        }
        return AppGroupPaths.confDirURL
    }
}
