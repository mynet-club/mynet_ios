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
        print("PASS node scope, fallback refusal, stale lease and ticket cleanup, idempotence, reactivation")
    }
}
