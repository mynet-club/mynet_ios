import Foundation

@main
struct ProbeSettingsTest {
    static func main() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let dir = home.appendingPathComponent("conf/online/42")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        func put(_ name: String) throws { try Data("old".utf8).write(to: dir.appendingPathComponent(name)) }
        try put("node.conf")
        precondition(ProbeSettings(home: home, node: "43", conf: dir.path) == nil)
        precondition(ProbeSettings(home: home, node: "42", conf: home.path) == nil)
        let settings = ProbeSettings(home: home, node: "42", conf: dir.path)!
        precondition(!settings.enabled)
        let conf = dir.appendingPathComponent("node.conf")
        let disabled = "当前配置未启用安全索引，无法自动配对"
        precondition(settings.automaticProbeHint == disabled)
        for (content, hint) in [("# safe-index on\nsafe-index off\n", disabled),
                                ("safe-index off\nsafe-index on\r\n", ""),
                                ("safe-index on\nsafe-index off", disabled),
                                ("safe-index invalid", "无法识别安全索引配置"),
                                (String(repeating: "x", count: 65537), "无法读取安全索引配置")] {
            try Data(content.utf8).write(to: conf)
            precondition(settings.automaticProbeHint == hint)
        }
        try put("node.conf")
        print("PASS automatic pairing prerequisites independent of v1 policy")
        for name in ["probe.policy", "probe.need", "probe.need.udp", "probe.need.read"] { try put(name) }
        try settings.setEnabled(true)
        precondition(settings.enabled)
        let files = try fm.contentsOfDirectory(atPath: dir.path)
        precondition(Set(files) == ["node.conf", "probe.enabled"])
        try put("probe.policy")
        try settings.setEnabled(true)
        precondition(fm.fileExists(atPath: dir.appendingPathComponent("probe.policy").path))
        try settings.setEnabled(false)
        precondition(!settings.enabled)
        try settings.setEnabled(true)
        precondition(!fm.fileExists(atPath: dir.appendingPathComponent("probe.policy").path))
        precondition(settings.policySummary(now: 100) == "等待网关策略")
        func summary(_ text: String) throws -> String {
            try Data(text.utf8).write(to: dir.appendingPathComponent("probe.policy"))
            return settings.policySummary(now: 100)
        }
        for (text, expected) in [("probe-v2 145 1\n42 43 987", "策略 probe-v2 · 1 对 · 剩余 45 秒"),
                                 ("probe-v1 105 0\n", "网关已响应，暂无配对任务"),
                                 ("probe-v1 100 0\n", "上次无配对任务，等待心跳刷新"),
                                 ("probe-v1 55 0\n", "上次无配对任务，等待心跳刷新"),
                                 ("probe-v2 54 0\n", "空策略已过期，请检查心跳"),
                                 ("probe-v1 100 1\n", "策略已过期"),
                                 ("probe-v1 146 0\n", "策略期限异常"),
                                 ("probe-v1 120 1025\n", "策略头无效"),
                                 ("probe-v2 120 1", "策略头无效")] {
            let result = try summary(text)
            precondition(result == expected)
        }
        print("PASS lease summary, expiry, bounds and truncation")
        print("PASS node scope, fallback refusal, stale lease and ticket cleanup, idempotence, reactivation")
    }
}
