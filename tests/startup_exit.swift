import Foundation

@main
struct StartupExitTest {
    static func main() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        func parse(_ config: String) throws -> (enabled: Bool, defaults: [StartupExit]) {
            try config.write(to: file, atomically: true, encoding: .utf8)
            return GnbConfigParser.parseProxyExits(file)
        }
        assert(GnbConfigParser.parseProxyExits(file) == (false, []))
        for (config, enabled, ids) in [
            ("proxy off\nexit 42", false, [UInt64]()),
            ("proxy on\n# exit 10", false, []),
            ("proxy on\nexit 42 w=2 order=1 # exit 10", true, [42]),
            ("proxy yes\nexit 42\nexit 10", true, [42, 10]),
            ("proxy on\nexit invalid", true, []),
            ("proxy on\n[group other]\nexit 30", true, []),
            ("proxy on\nexit 20 order=2\nexit 10 order=1\nexit 20", true, [20, 10])
        ] {
            let actual = try parse(config)
            assert(actual.enabled == enabled && actual.defaults.map { $0.id } == ids)
        }
        let exits = try parse("""
        proxy on
        [default]
        exit 20 order=2
        exit 10 w=5 order=1
        exit 11 w=3 order=1
        [group other]
        exit 30
        """).defaults
        assert(exits.map { $0.id } == [10, 11, 20])
        assert(StartupExit.preferred(exits) { _ in false }.isEmpty)
        assert(StartupExit.preferred(exits) { $0 == 20 }.map { $0.id } == [20])
        assert(StartupExit.preferred(exits) { $0 != 10 }.map { $0.id } == [11])
        assert(StartupExit.preferred(exits) { _ in true }.map { $0.id } == [10, 11])
        print("PASS startup exit selection, default group, failover and equal priorities")
    }
}
