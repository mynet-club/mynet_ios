import Foundation

struct PeerInfo: Identifiable, Equatable {
    let id: String
    var ip: String
    var wanIp: String
    var direct: Bool
    var latencyMs: Int
    var rx: UInt64
    var tx: UInt64
    var lastSeen: UInt64

    var proxyReady = false
    var connectionStatus = ""
    var transport = ""
    var lanDirect = false
    var pathBadgeCode: String {
        let nativeDirect = direct && (connectionStatus == "direct" || connectionStatus.isEmpty)
        guard nativeDirect || connectionStatus == "relay" else { return "N" }
        if transport == "utc_tcp" { return "T" }
        if connectionStatus == "relay" { return "R" }
        return lanDirect && isLANNeighbor() ? "L" : "D"
    }
    var displayRTT: Int? {
        // The bridge currently measures native v4/v6 pongs only.
        ["L", "D"].contains(pathBadgeCode) && latencyMs > 0 ? latencyMs : nil
    }
    var pathFullLabel: String {
        switch pathBadgeCode {
        case "L": return "局域网直连"
        case "D": return "普通直连"
        case "T": return "TCP 连接（UTC · TCP）"
        case "R": return "中继"
        default: return "未连接"
        }
    }
    var lanVerifiedAt: UInt64 = 0
    var lanSession = false
    var lanEvidence = 0
    var lanGatewayStatus = -4
    func isLANNeighbor(at now: UInt64 = UInt64(Date().timeIntervalSince1970)) -> Bool {
        transport != "utc_tcp" && lanVerifiedAt > 0 && now >= lanVerifiedAt && now - lanVerifiedAt <= (lanDirect && lanSession ? 75 : 6)
    }
    var online: Bool { direct || connectionStatus == "relay" }
    var linkLabel: String {
        guard online else { return "未连接" }
        if transport == "utc_tcp" { return "UTC · TCP" }
        return direct ? "直连" : "中继"
    }
}

enum GnbIPCCommand: String {
    case status = "STATUS"
    case peers = "PEERS"
    case rebind = "REBIND"
    case dnsReload = "DNS_RELOAD"
    case dnsRefresh = "DNS_REFRESH"
}

enum GnbTunnelOptions {
    static let confDir = "confDir"
    static let mode = "mode"
    static let gateway = "gateway"
    static let deviceName = "deviceName"
}

struct GnbStatusPayload: Codable {
    var running: Bool
    var uuid: UInt64?
    var ip4: String?
    var peersOnline: UInt64?
    var peersTotal: UInt64?
    var rxBytes: UInt64?
    var txBytes: UInt64?
    var startedAt: Int64?
    var mode: String?
    var proxyEnabled: Bool?
    var proxyClient: Bool?
    var defaultExits: [StartupExit]?
    var smartDns: Bool?
    // Health belongs to the tunnel while the foreground agent is passive.
    var controlSample: TimeInterval?
    var controlHeartbeat: Bool?
    var controlLastBeat: TimeInterval?
    var controlWS: Bool?
    var controlTimeout: Bool?
    var waitingForReply: Bool?
}

enum GnbStatusStore {
    static func readStatus() -> GnbStatusPayload? {
        guard let data = try? Data(contentsOf: AppGroupPaths.statusJSONURL) else { return nil }
        return try? JSONDecoder().decode(GnbStatusPayload.self, from: data)
    }

    static func readPeers() -> [PeerInfo] {
        guard let data = try? Data(contentsOf: AppGroupPaths.peersJSONURL),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return arr.compactMap { obj in
            guard let id = obj["id"] as? String, !id.isEmpty else { return nil }
            return PeerInfo(
                id: id,
                ip: (obj["ip"] as? String) ?? "",
                wanIp: (obj["wan_ip"] as? String) ?? "",
                direct: (obj["direct"] as? Bool) ?? false,
                latencyMs: (obj["latency_ms"] as? NSNumber)?.intValue ?? 0,
                rx: UInt64(max(0, (obj["rx"] as? NSNumber)?.int64Value ?? 0)),
                tx: UInt64(max(0, (obj["tx"] as? NSNumber)?.int64Value ?? 0)),
                lastSeen: UInt64(max(0, (obj["last_seen"] as? NSNumber)?.int64Value ?? 0)),
                proxyReady: (obj["proxy_ready"] as? Bool) ?? false,
                connectionStatus: obj["connection_status"] as? String ?? "",
                transport: obj["transport"] as? String ?? "",
                lanDirect: obj["lan_direct"] as? Bool ?? false,
                lanVerifiedAt: (obj["lan_verified_at"] as? NSNumber)?.uint64Value ?? 0,
                lanSession: obj["lan_session"] as? Bool ?? false,
                lanEvidence: (obj["lan_evidence"] as? NSNumber)?.intValue ?? 0,
                lanGatewayStatus: (obj["lan_gateway_status"] as? NSNumber)?.intValue ?? -4
            )
        }
    }

    static func writeStatus(_ payload: GnbStatusPayload) {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(payload) {
            try? data.write(to: AppGroupPaths.statusJSONURL, options: .atomic)
        }
    }

    static func writeLastError(_ message: String) {
        try? message.data(using: .utf8)?.write(to: AppGroupPaths.lastErrorURL, options: .atomic)
    }

    static func clearLastError() {
        try? FileManager.default.removeItem(at: AppGroupPaths.lastErrorURL)
    }

    static func readLastError() -> String {
        guard let data = try? Data(contentsOf: AppGroupPaths.lastErrorURL),
              let s = String(data: data, encoding: .utf8) else { return "" }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
