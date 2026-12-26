import Foundation
import Darwin

// The Agent owns discovery and leases. The app only selects the next startup mode.
struct ProbeSettings {
    let directory: URL

    init?(home: URL, node: String, conf: String) {
        guard let id = UInt64(node), id > 0, String(id) == node, !conf.isEmpty else { return nil }
        let expected = home.resolvingSymlinksInPath().appendingPathComponent("conf/online/\(node)", isDirectory: true)
        let actual = URL(fileURLWithPath: conf, isDirectory: true).resolvingSymlinksInPath()
        guard actual.path == expected.path,
              FileManager.default.fileExists(atPath: actual.appendingPathComponent("node.conf").path)
        else { return nil }
        directory = actual
    }

    private var marker: URL { directory.appendingPathComponent("probe.enabled") }
    var enabled: Bool { FileManager.default.fileExists(atPath: marker.path) }

    // The managed renderer emits safe-index on/off. Absence defaults to off.
    // This is a configuration hint only. Manual v1 grants still work without it.
    var automaticProbeHint: String {
        guard let file = try? FileHandle(forReadingFrom: directory.appendingPathComponent("node.conf"))
        else { return "无法读取安全索引配置" }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 65537), data.count <= 65536,
              let config = String(data: data, encoding: .utf8)
        else { return "无法读取安全索引配置" }
        var safe = false
        for line in config.split(whereSeparator: { $0.isNewline }) where line.hasPrefix("safe-index ") {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count >= 2, fields[1] == "on" || fields[1] == "off"
            else { return "无法识别安全索引配置" }
            safe = fields[1] == "on"
        }
        return safe ? "" : "当前配置未启用安全索引，无法自动配对"
    }

    // Display only the local header. The native core validates the complete grant.
    func policySummary(now: Int64) -> String {
        guard enabled else { return "默认探测" }
        guard let file = try? FileHandle(forReadingFrom: directory.appendingPathComponent("probe.policy"))
        else { return "等待网关策略" }
        defer { try? file.close() }
        guard let bytes = try? file.read(upToCount: 80), let end = bytes.firstIndex(of: 10),
              let header = String(data: bytes[..<end], encoding: .utf8) else { return "策略头无效" }
        let fields = header.split(separator: " ")
        guard fields.count == 3, ["probe-v1", "probe-v2"].contains(String(fields[0])),
              let expiry = Int64(fields[1]), let pairs = UInt16(fields[2]), pairs <= 1024
        else { return "策略头无效" }
        // Idle snapshots expire in 5 s, usually before the next heartbeat.
        // Never present a previous empty snapshot as an active grant.
        if pairs == 0 {
            guard expiry <= now + 45 else { return "策略期限异常" }
            if expiry > now { return "网关已响应，暂无配对任务" }
            return expiry >= now - 45 ? "上次无配对任务，等待心跳刷新" : "空策略已过期，请检查心跳"
        }
        guard expiry > now else { return "策略已过期" }
        guard expiry <= now + 45 else { return "策略期限异常" }
        return "策略 \(fields[0]) · \(pairs) 对 · 剩余 \(expiry - now) 秒"
    }

    func setEnabled(_ value: Bool) throws {
        guard enabled != value else { return }
        func removeFile(_ url: URL) throws {
            if unlink(url.path) != 0 && errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if !value {
            try removeFile(marker)
            return
        }
        // Never revive a previous activation's leases, pending needs or observation tickets.
        for name in ["probe.policy", "probe.need", "probe.need.udp", "probe.need.read"] {
            let file = directory.appendingPathComponent(name)
            try removeFile(file)
        }
        try Data("probe-v1+native\n".utf8).write(to: marker, options: .atomic)
    }
}
