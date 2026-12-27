import Foundation

enum GnbRouteMode: String, CaseIterable {
    case rule = "rule"
    case bypassLan = "bypass_lan"
    case global = "global"

    var title: String {
        switch self {
        case .rule: return "仅内网"
        case .bypassLan: return "智能分流"
        case .global: return "全局模式"
        }
    }

    var summary: String { title }

    func description(region: String) -> String {
        let geo = region == "international" ? "当地" : "国内"
        switch self {
        case .rule:
            return "仅组网内网段走隧道，日常上网直连，延迟最低"
        case .bypassLan:
            return "排除内网与\(geo) IP，国内直连 · 跨境与内网走出口"
        case .global:
            return "全部流量及出口 DNS 经选定的代理出口转发"
        }
    }

    static func from(_ wire: String?) -> GnbRouteMode {
        switch (wire ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "bypass_lan", "smart", "proxy_split": return .bypassLan
        case "global", "all": return .global
        default: return .rule
        }
    }
}

enum GnbIPv4 {
    static func parse(_ ip: String) -> UInt32? {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for p in parts {
            guard !p.isEmpty, p.count <= 3, let v = UInt32(p), v <= 255 else { return nil }
            value = (value << 8) | v
        }
        return value
    }

    static func isValid(_ ip: String) -> Bool {
        parse(ip) != nil
    }

    static func string(_ value: UInt32) -> String {
        "\((value >> 24) & 0xFF).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }

    static func prefixToMask(_ prefix: Int) -> String {
        let p = max(0, min(32, prefix))
        let mask: UInt32 = p == 0 ? 0 : (0xFFFFFFFF << UInt32(32 - p))
        return string(mask)
    }

    static func netmaskToPrefix(_ mask: String) -> Int? {
        let trimmed = mask.trimmingCharacters(in: .whitespaces)
        if let n = Int(trimmed), n >= 0, n <= 32 { return n }
        guard let v = parse(trimmed) else { return nil }
        var bits = 0
        var x = v
        while x != 0 {
            bits += Int(x & 1)
            x >>= 1
        }
        return bits
    }

    static func maskNetwork(ip: String, prefix: Int) -> String? {
        guard let v = parse(ip) else { return nil }
        let p = max(0, min(32, prefix))
        let mask: UInt32 = p == 0 ? 0 : (0xFFFFFFFF << UInt32(32 - p))
        return string(v & mask)
    }

    static func toGnbIpv6(_ ipv4: String) -> String? {
        guard let v = parse(ipv4) else { return nil }
        let hi = (v >> 16) & 0xFFFF
        let lo = v & 0xFFFF
        return String(format: "64:ff9b::%x:%x", hi, lo)
    }
}

struct GnbRouteEntry: Hashable {
    let destination: String
    let subnetMask: String
}

struct StartupExit: Codable, Equatable {
    let id: UInt64
    let order: UInt16

    // This describes the preferred available tier, not a per-flow decision.
    static func preferred(_ exits: [StartupExit], eligible: (UInt64) -> Bool) -> [StartupExit] {
        let ready = exits.filter { eligible($0.id) }
        guard let first = ready.first else { return [] }
        return ready.filter { $0.order == first.order }
    }
}

struct GnbTunSpec {
    let nodeId: UInt64
    let localIpv4: String
    let ipv4PrefixLength: Int
    let mtu: Int
    let routes: [GnbRouteEntry]
    let routeMode: GnbRouteMode
    let enableIpv6Route: Bool
    let dnsServers: [String]
    let allowedApps: [String]
    let disallowedApps: [String]
    let hasDefaultGatewayInRouteConf: Bool
    let hasProxyExitInProxyConf: Bool
    let startupExits: [StartupExit]
    let excludedIPv4Addresses: [String]

    var ipv4SubnetMask: String { GnbIPv4.prefixToMask(ipv4PrefixLength) }
}

enum GnbConfigError: LocalizedError {
    case missingFile(String)
    case missingNodeId
    case missingLocalRoute(UInt64)
    case missingSecurityKeys(URL)
    case invalidConfig(String)

    var errorDescription: String? {
        switch self {
        case .missingFile(let name):
            return "缺少配置文件: \(name)"
        case .missingNodeId:
            return "node.conf 未配置有效的 nodeid"
        case .missingLocalRoute(let id):
            return "route.conf 中未找到本机节点 \(id) 的地址条目"
        case .missingSecurityKeys(let url):
            return "缺少节点私钥: security/\(url.lastPathComponent)（请重新绑定设备）"
        case .invalidConfig(let msg):
            return msg
        }
    }
}

enum GnbConfigParser {
    static let defaultCleanDns = ["1.1.1.1", "8.8.8.8"]
    static let vpnConfNames = ["ios_vpn.conf", "android_vpn.conf"]

    static func parseAndValidate(confDir: URL, modeOverride: GnbRouteMode? = nil) throws -> GnbTunSpec {
        let fm = FileManager.default
        let nodeConf = confDir.appendingPathComponent("node.conf")
        let routeConf = confDir.appendingPathComponent("route.conf")
        let addressConf = confDir.appendingPathComponent("address.conf")

        guard fm.fileExists(atPath: nodeConf.path) else { throw GnbConfigError.missingFile("node.conf") }
        guard fm.fileExists(atPath: routeConf.path) else { throw GnbConfigError.missingFile("route.conf") }
        guard fm.fileExists(atPath: addressConf.path) else { throw GnbConfigError.missingFile("address.conf") }

        let nodeText = (try? String(contentsOf: nodeConf, encoding: .utf8)) ?? ""
        var nodeId: UInt64?
        var mtu = 1280
        for raw in nodeText.components(separatedBy: .newlines) {
            let line = raw.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if line.isEmpty { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { continue }
            if parts[0] == "nodeid" {
                nodeId = UInt64(parts[1])
            } else if parts[0] == "mtu", let v = Int(parts[1]), v >= 576, v <= 1500 {
                mtu = v
            }
        }
        guard let resolvedId = nodeId else { throw GnbConfigError.missingNodeId }

        let privKey = confDir.appendingPathComponent("security/\(resolvedId).private")
        guard fm.fileExists(atPath: privKey.path) else { throw GnbConfigError.missingSecurityKeys(privKey) }

        let routeText = (try? String(contentsOf: routeConf, encoding: .utf8)) ?? ""
        var localIpv4: String?
        var localPrefix = 32
        var hasDefaultGw = false
        var extraRoutes = Set<GnbRouteEntry>()
        for raw in routeText.components(separatedBy: .newlines) {
            let line = raw.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if line.isEmpty { continue }
            let sep: Character = line.contains("|") ? "|" : "/"
            let fields = line.split(separator: sep).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 3, let rowId = UInt64(fields[0]) else { continue }
            let ip = fields[1]
            let mask = fields[2]
            guard let prefix = GnbIPv4.netmaskToPrefix(mask) else { continue }
            if rowId == resolvedId {
                localIpv4 = ip
                localPrefix = prefix
            } else if GnbIPv4.isValid(ip) {
                if ip == "0.0.0.0" && prefix == 0 {
                    hasDefaultGw = true
                } else if prefix >= 1 && prefix <= 32, let net = GnbIPv4.maskNetwork(ip: ip, prefix: prefix) {
                    extraRoutes.insert(GnbRouteEntry(destination: net, subnetMask: GnbIPv4.prefixToMask(prefix)))
                }
            }
        }
        guard let resolvedIpv4 = localIpv4, localPrefix >= 0, localPrefix <= 32 else {
            throw GnbConfigError.missingLocalRoute(resolvedId)
        }
        let localSubnetNet = GnbIPv4.maskNetwork(ip: resolvedIpv4, prefix: localPrefix) ?? resolvedIpv4
        let localSubnet = GnbRouteEntry(destination: localSubnetNet, subnetMask: GnbIPv4.prefixToMask(localPrefix))
        var allRoutes = [localSubnet]
        allRoutes.append(contentsOf: extraRoutes.filter { $0 != localSubnet }.sorted { $0.destination < $1.destination })

        var fileMode: GnbRouteMode = .rule
        var enableIpv6Route = false
        var dnsList: [String] = []
        var allowedApps: [String] = []
        var disallowedApps: [String] = []
        var vpnConfText: String?
        for name in vpnConfNames {
            let url = confDir.appendingPathComponent(name)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                vpnConfText = text
                break
            }
        }
        if let text = vpnConfText {
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if line.isEmpty { continue }
                guard let eq = line.firstIndex(where: { $0 == "=" || $0 == " " || $0 == "\t" }) else { continue }
                let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                switch key {
                case "mode":
                    fileMode = GnbRouteMode.from(value)
                case "ipv6_route":
                    enableIpv6Route = ["on", "true", "1", "yes"].contains(value.lowercased())
                case "dns":
                    for t in value.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init) where GnbIPv4.isValid(t) {
                        if !dnsList.contains(t) { dnsList.append(t) }
                    }
                case "allowed_apps":
                    for t in value.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init) where !t.isEmpty {
                        if !allowedApps.contains(t) { allowedApps.append(t) }
                    }
                case "disallowed_apps":
                    for t in value.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init) where !t.isEmpty {
                        if !disallowedApps.contains(t) { disallowedApps.append(t) }
                    }
                default:
                    break
                }
            }
        }
        if !allowedApps.isEmpty && !disallowedApps.isEmpty {
            throw GnbConfigError.invalidConfig("vpn 配置不能同时指定 allowed_apps 与 disallowed_apps")
        }

        let resolvedMode = modeOverride ?? fileMode
        let (hasProxyExit, defaults) = parseProxyExits(confDir.appendingPathComponent("proxy.conf"))
        let resolvedDns: [String]
        if !dnsList.isEmpty {
            resolvedDns = dnsList
        } else if resolvedMode == .global || resolvedMode == .bypassLan || hasProxyExit {
            resolvedDns = defaultCleanDns
        } else {
            resolvedDns = []
        }

        var excluded: [String] = []
        let addrText = (try? String(contentsOf: addressConf, encoding: .utf8)) ?? ""
        for raw in addrText.components(separatedBy: .newlines) {
            let line = raw.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if line.isEmpty { continue }
            let sep: Character = line.contains("|") ? "|" : "/"
            let cols = line.split(separator: sep).map { $0.trimmingCharacters(in: .whitespaces) }
            guard cols.count >= 4 else { continue }
            let host = cols[2]
            if GnbIPv4.isValid(host) && !excluded.contains(host) {
                excluded.append(host)
            }
        }

        return GnbTunSpec(
            nodeId: resolvedId,
            localIpv4: resolvedIpv4,
            ipv4PrefixLength: localPrefix,
            mtu: mtu,
            routes: allRoutes,
            routeMode: resolvedMode,
            enableIpv6Route: enableIpv6Route,
            dnsServers: resolvedDns,
            allowedApps: allowedApps,
            disallowedApps: disallowedApps,
            hasDefaultGatewayInRouteConf: hasDefaultGw,
            hasProxyExitInProxyConf: hasProxyExit,
            startupExits: resolvedMode == .rule ? [] : defaults,
            excludedIPv4Addresses: excluded
        )
    }

    static func parseProxyExits(_ proxyConf: URL) -> (enabled: Bool, defaults: [StartupExit]) {
        guard let text = try? String(contentsOf: proxyConf, encoding: .utf8) else { return (false, []) }
        var proxyOn = false
        var hasExit = false
        var inDefault = true
        var exits: [StartupExit] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if line.hasPrefix("[") {
                inDefault = line.lowercased() == "[default]"
                continue
            }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { continue }
            switch parts[0].lowercased() {
            case "proxy":
                proxyOn = ["on", "1", "true", "yes"].contains(parts[1].lowercased())
            case "exit":
                hasExit = true
                // Keep destination-specific groups out of the default tier.
                guard inDefault, exits.count < 8, let id = UInt64(parts[1]), id != 0 else { continue }
                let order = parts.dropFirst(2).first { $0.hasPrefix("order=") }
                    .flatMap { UInt16($0.dropFirst(6)) } ?? 0
                exits.append(StartupExit(id: id, order: order))
            default:
                break
            }
        }
        guard proxyOn else { return (false, []) }
        var seen = Set<UInt64>()
        return (hasExit, exits.sorted { $0.order < $1.order }.filter { seen.insert($0.id).inserted })
    }
}
