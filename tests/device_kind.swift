import Foundation

@main
struct DeviceKindChecks {
    static func main() throws {
        if let path = ProcessInfo.processInfo.environment["MYNET_DEVICE_CASES"] {
            let rows = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
            precondition(rows.count >= 7)
            for row in rows {
                let fields = row.components(separatedBy: "\t")
                let data = DeviceKind.metadata(["os_type": " ", "platform": fields[0], "hardware": fields[1]])
                precondition(DeviceKind.resolve(platform: data.platform, hints: data.hardware).asset == "ic_device_" + fields[2])
            }
            print("PASS shared device cases", rows.count)
        }
        let cloud = DeviceKind.metadata(["os": "linux", "kernel_version": "6.1-cloud-amd64"])
        precondition(DeviceKind.resolve(platform: cloud.platform, hints: cloud.hardware) == .cloudhost)
        let cases: [(String, String, DeviceKind)] = [
            ("darwin", "Mac14,12", .macmini), ("macOS", "Mac 笔记本", .laptop),
            ("darwin", "iMac", .imac), ("linux", "OpenWrt", .router),
            ("linux", "群晖", .nas), ("windows", "云服务器", .cloudhost),
            ("android", "MacBook", .android), ("", "xiaomi_15s_pro", .xiaomi),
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
        precondition(DeviceKind.allCases.count == 31)
        for device in DeviceKind.allCases {
            let url = URL(fileURLWithPath: "gnb_ios/App/Assets.xcassets/\(device.asset).imageset/\(device.rawValue).svg")
            let svg = try String(contentsOf: url, encoding: .utf8)
            precondition(svg.contains("<path ") && svg.contains("viewBox=\"0 0 24 24\""))
        }
        print("PASS 31 device assets, type precedence and presence boundaries")
    }
}
