import Foundation

@main
struct StartupExitTest {
    static func main() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        func parse(_ config: String) throws -> (Bool, UInt64) {
            try config.write(to: file, atomically: true, encoding: .utf8)
            return GnbConfigParser.parseProxyExits(file)
        }
        assert(GnbConfigParser.parseProxyExits(file) == (false, 0))
        for (config, enabled, id) in [
            ("proxy off\nexit 42", false, UInt64(0)),
            ("proxy on\n# exit 10", false, 0),
            ("proxy on\nexit 42 w=2 order=1 # exit 10", true, 42),
            ("proxy yes\nexit 42\nexit 10", true, 0),
            ("proxy on\nexit invalid", true, 0)
        ] {
            let actual = try parse(config)
            assert(actual == (enabled, id))
        }
        print("PASS startup exit selection")
    }
}
