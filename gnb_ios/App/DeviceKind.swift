import Foundation

// Same device artwork and precedence as Android DeviceKind.
enum DeviceKind: String, CaseIterable {
    case router, macmini, laptop, imac, tablet, phone, android, nas, cloudhost, mac, windows, linux, server, mobile, unknown

    var asset: String { "ic_device_" + rawValue }
    var tint: String {
        switch self {
        case .router: return "#008795"
        case .macmini: return "#2869C1"
        case .laptop: return "#2869C1"
        case .imac: return "#2869C1"
        case .tablet: return "#6366CA"
        case .phone: return "#5264CC"
        case .android: return "#078757"
        case .nas: return "#5873BC"
        case .cloudhost: return "#6851C9"
        case .mac: return "#2869C1"
        case .windows: return "#1174CD"
        case .linux: return "#087F99"
        case .server: return "#B46219"
        case .mobile: return "#5467BC"
        case .unknown: return "#2875B9"
        }
    }

    private static let patterns: [(DeviceKind, NSRegularExpression)] = [
        (.router, try! NSRegularExpression(pattern: "openwrt|immortalwrt|istoreos|lede\\b|router|路由器", options: .caseInsensitive)),
        (.macmini, try! NSRegularExpression(pattern: "mac[ _-]*mini|mac14,(3|12)\\b|mac16,(10|11)\\b", options: .caseInsensitive)),
        (.laptop, try! NSRegularExpression(pattern: "mac[ _-]*book|mac\\s*笔记本", options: .caseInsensitive)),
        (.imac, try! NSRegularExpression(pattern: "imac", options: .caseInsensitive)),
        (.tablet, try! NSRegularExpression(pattern: "ipad|tablet|平板", options: .caseInsensitive)),
        (.phone, try! NSRegularExpression(pattern: "iphone|\\bios\\b", options: .caseInsensitive)),
        (.android, try! NSRegularExpression(pattern: "android|安卓|(xiaomi|redmi|pixel|小米|红米)[ _-]*[0-9]", options: .caseInsensitive)),
        (.nas, try! NSRegularExpression(pattern: "synology|diskstation|qnap|truenas|群晖|威联通|\\bnas\\b", options: .caseInsensitive)),
        (.cloudhost, try! NSRegularExpression(pattern: "\\b(vps|ec2|lightsail|aws|gcp|azure|aliyun|digitalocean)\\b|cloud[ _-]*(server|host|vm)|云主机|云服务器|阿里云|腾讯云", options: .caseInsensitive)),
        (.mac, try! NSRegularExpression(pattern: "darwin|macos|mac os|\\bmac\\b", options: .caseInsensitive)),
        (.windows, try! NSRegularExpression(pattern: "windows|\\bwin(32|64|10|11)?\\b", options: .caseInsensitive)),
        (.linux, try! NSRegularExpression(pattern: "linux|ubuntu|debian|centos|fedora|alpine|rocky|red hat|archlinux", options: .caseInsensitive)),
        (.server, try! NSRegularExpression(pattern: "server|服务器", options: .caseInsensitive)),
        (.mobile, try! NSRegularExpression(pattern: "手机|smartphone", options: .caseInsensitive)),
    ]

    static func online(_ status: String, heartbeat: Double, now: Double = Date().timeIntervalSince1970) -> Bool {
        status == "online" && heartbeat > 0 && (0...180).contains(now - heartbeat)
    }

    private static func classify(_ value: String) -> DeviceKind {
        let range = NSRange(value.startIndex..., in: value)
        return patterns.first { $0.1.firstMatch(in: value, range: range) != nil }?.0 ?? .unknown
    }

    static func resolve(platform: String, hints: String) -> DeviceKind {
        let os = classify(platform)
        let hint = classify(hints)
        if os == .unknown { return hint }
        if os == .mac && [.macmini, .laptop, .imac].contains(hint) { return hint }
        if os == .linux && [.router, .nas, .android].contains(hint) { return hint }
        if hint == .cloudhost && [.linux, .server, .windows].contains(os) { return hint }
        return os
    }
}
