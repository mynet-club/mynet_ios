import Foundation

struct GnbRouteEntry: Hashable {
    let destination: String
    let subnetMask: String
}

struct GnbTunnelConfig {
    let localNodeId: UInt64
    let ipv4Address: String
    let ipv4SubnetMask: String
    let mtu: Int
    let includedIPv4Routes: [GnbRouteEntry]
    let excludedIPv4Addresses: [String]
}

enum GnbConfigError: LocalizedError {
    case missingFile(String)
    case missingNodeId
    case missingLocalRoute(UInt64)
    case missingSecurityKeys

    var errorDescription: String? {
        switch self {
        case .missingFile(let name):
            return "Missing required config file: \(name)"
        case .missingNodeId:
            return "node.conf does not specify a valid 'nodeid'"
        case .missingLocalRoute(let id):
            return "route.conf does not contain an entry for local nodeid \(id)"
        case .missingSecurityKeys:
            return "security/ directory is missing private/public key files"
        }
    }
}

enum GnbConfigParser {
    static func parseAndValidate(confDir: URL) throws -> GnbTunnelConfig {
        let fm = FileManager.default
        let nodeConfURL = confDir.appendingPathComponent("node.conf")
        let routeConfURL = confDir.appendingPathComponent("route.conf")
        let addressConfURL = confDir.appendingPathComponent("address.conf")
        let securityDirURL = confDir.appendingPathComponent("security", isDirectory: true)

        guard fm.fileExists(atPath: nodeConfURL.path) else { throw GnbConfigError.missingFile("node.conf") }
        guard fm.fileExists(atPath: routeConfURL.path) else { throw GnbConfigError.missingFile("route.conf") }
        guard fm.fileExists(atPath: addressConfURL.path) else { throw GnbConfigError.missingFile("address.conf") }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: securityDirURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw GnbConfigError.missingSecurityKeys
        }

        // 1. Parse node.conf
        let nodeText = try String(contentsOf: nodeConfURL, encoding: .utf8)
        var nodeId: UInt64?
        var mtu = 1280

        for rawLine in nodeText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let key = String(parts[0])
            let val = String(parts[1])
            if key == "nodeid" {
                nodeId = UInt64(val)
            } else if key == "mtu", let parsedMtu = Int(val), parsedMtu >= 576 && parsedMtu <= 1500 {
                mtu = parsedMtu
            }
        }

        guard let localId = nodeId else {
            throw GnbConfigError.missingNodeId
        }

        // 2. Parse route.conf (format: nodeid|ip|mask or nodeid/ip/mask)
        let routeText = try String(contentsOf: routeConfURL, encoding: .utf8)
        var localIP: String?
        var localMask: String?
        var routes: Set<GnbRouteEntry> = []

        for rawLine in routeText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let sep: Character = line.contains("|") ? "|" : "/"
            let cols = line.split(separator: sep).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard cols.count >= 3 else { continue }

            if let entryId = UInt64(cols[0]) {
                let ip = cols[1]
                let mask = cols[2]
                // Upstream semantics (gnb_conf_file.c load_route_config): an entry whose
                // last octet is non-zero is the node's host tun address; zero is a
                // routed subnet via that node. First host-style entry wins.
                if entryId == localId && localIP == nil && isHostStyleIPv4(ip) {
                    localIP = ip
                    localMask = mask
                }
                if let network = maskIPv4(ip: ip, mask: mask) {
                    // Never install a default route: capturing 0.0.0.0/0 would route
                    // GNB's own UDP relay/index traffic into the tunnel (loop).
                    if mask != "0.0.0.0" {
                        routes.insert(GnbRouteEntry(destination: network, subnetMask: mask))
                    }
                }
            }
        }

        guard let ipv4 = localIP, let mask = localMask else {
            throw GnbConfigError.missingLocalRoute(localId)
        }
        // An empty includedRoutes array is ambiguous on iOS (may fall back to the
        // default route and capture everything). Never hand it to the tunnel.
        guard !routes.isEmpty else {
            throw GnbConfigError.missingLocalRoute(localId)
        }

        // 3. Parse address.conf to collect static IPv4 endpoints for excludedRoutes
        let addrText = try String(contentsOf: addressConfURL, encoding: .utf8)
        var excluded: Set<String> = []
        for rawLine in addrText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let sep: Character = line.contains("|") ? "|" : "/"
            let cols = line.split(separator: sep).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard cols.count >= 4 else { continue }
            let host = cols[2]
            if isIPv4Literal(host) {
                excluded.insert(host)
            }
        }

        return GnbTunnelConfig(
            localNodeId: localId,
            ipv4Address: ipv4,
            ipv4SubnetMask: mask,
            mtu: mtu,
            includedIPv4Routes: Array(routes),
            excludedIPv4Addresses: Array(excluded)
        )
    }

    private static func isIPv4Literal(_ s: String) -> Bool {
        var addr = in_addr()
        return s.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
    }

    private static func isHostStyleIPv4(_ s: String) -> Bool {
        guard isIPv4Literal(s), let lastOctet = s.split(separator: ".").last, let v = UInt8(lastOctet) else {
            return false
        }
        return v != 0
    }

    private static func maskIPv4(ip: String, mask: String) -> String? {
        var ipAddr = in_addr()
        var maskAddr = in_addr()
        guard ip.withCString({ inet_pton(AF_INET, $0, &ipAddr) == 1 }),
              mask.withCString({ inet_pton(AF_INET, $0, &maskAddr) == 1 }) else {
            return nil
        }
        var netAddr = in_addr(s_addr: ipAddr.s_addr & maskAddr.s_addr)
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &netAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buf)
    }
}
