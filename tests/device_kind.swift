import Foundation

@main
struct DeviceKindChecks {
    static func main() throws {
        let cases: [(String, String, DeviceKind)] = [
            ("darwin", "Mac14,12", .macmini), ("macOS", "Mac 笔记本", .laptop),
            ("darwin", "iMac", .imac), ("linux", "OpenWrt", .router),
            ("linux", "群晖", .nas), ("windows", "云服务器", .cloudhost),
            ("android", "MacBook", .android), ("", "xiaomi_15s_pro", .android),
            ("windows", "PVE", .windows), ("ios", "iPhone 13", .phone),
            ("", "家庭", .unknown)
        ]
        for (os, hints, kind) in cases {
            precondition(DeviceKind.resolve(platform: os, hints: hints) == kind)
        }
        precondition(DeviceKind.online("online", heartbeat: 1000, now: 1180))
        precondition(!DeviceKind.online("online", heartbeat: 1000, now: 1181))
        precondition(!DeviceKind.online("offline", heartbeat: 1000, now: 1000))
        precondition(!DeviceKind.online("unknown", heartbeat: 1000, now: 1000))
        precondition(!DeviceKind.online("online", heartbeat: 1001, now: 1000))
        precondition(DeviceKind.allCases.count == 15)
        for device in DeviceKind.allCases {
            let url = URL(fileURLWithPath: "gnb_ios/App/Assets.xcassets/\(device.asset).imageset/\(device.rawValue).svg")
            let svg = try String(contentsOf: url, encoding: .utf8)
            precondition(svg.contains("<path ") && svg.contains("viewBox=\"0 0 24 24\""))
        }
        print("PASS 15 device assets, type precedence and presence boundaries")
    }
}
