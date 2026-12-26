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
        try Data("probe-v1\n".utf8).write(to: marker, options: .atomic)
    }
}
