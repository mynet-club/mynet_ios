import Foundation

// Same device artwork and precedence as Android DeviceKind.
enum DeviceKind: String, CaseIterable {
    case router, macmini, laptop, imac, tablet, phone, android, nas, cloudhost, mac, windows, linux, server, mobile, unknown

    case xiaomi, oppo, vivo, huawei, samsung, google, lg, oneplus, honor, motorola, sony, realme, asus, nothing, wired, wireless

    var asset: String { "ic_device_" + rawValue }
    var tint: String {
        switch self {
        case .xiaomi, .oppo, .vivo, .huawei, .samsung, .google, .lg, .oneplus, .honor, .motorola, .sony, .realme, .asus, .nothing: return "#078757"
        case .wired, .wireless, .router: return "#008795"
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

    static func metadata(_ item: [String: Any]) -> (platform: String, hardware: String) {
        func field(_ key: String) -> String {
            let value = (item[key] as? String) ?? (item[key] as? NSNumber)?.stringValue ?? ""
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let platform = ["os_type", "os_name", "os", "platform"].map(field).first { !$0.isEmpty } ?? ""
        let kernel = field("kernel_version")
        let cloud = !field("cloud_provider").isEmpty ||
            kernel.range(of: "-(cloud(-[a-z0-9]+)?|aws|azure|gcp|oracle-cloud|aliyun)([-.+]|$)",
                         options: [.regularExpression, .caseInsensitive]) != nil
        let hints = ["manufacturer", "brand", "hardware_model", "device_model", "device_type", "device_name", "hostname",
                     "machine_name", "virtualization", "os_name", "hardware", "model"]
            .map(field).joined(separator: " ")
        let wifi = (item["wifi_capable"] as? Bool).map { " wifi_capable=\($0)" } ?? ""
        return (platform, hints + wifi + (cloud ? " cloud host" : ""))
    }

    static func online(_ status: String, heartbeat: Double, now: Double = Date().timeIntervalSince1970) -> Bool {
        status == "online" && heartbeat > 0 && (0...180).contains(now - heartbeat)
    }

    private static func classify(_ value: String) -> DeviceKind {
        let range = NSRange(value.startIndex..., in: value)
        return patterns.first { $0.1.firstMatch(in: value, range: range) != nil }?.0 ?? .unknown
    }

    private static let brands: [(DeviceKind, NSRegularExpression)] = [
        (.xiaomi, try! NSRegularExpression(pattern: "xiaomi|redmi|poco|小米|红米", options: .caseInsensitive)),
        (.oppo, try! NSRegularExpression(pattern: "oppo|opple", options: .caseInsensitive)),
        (.vivo, try! NSRegularExpression(pattern: "vivo|iqoo", options: .caseInsensitive)),
        (.huawei, try! NSRegularExpression(pattern: "huawei|华为|鸿蒙|harmonyos", options: .caseInsensitive)),
        (.samsung, try! NSRegularExpression(pattern: "samsung|sansung|galaxy|三星|sm-[agfs][0-9]", options: .caseInsensitive)),
        (.google, try! NSRegularExpression(pattern: "pixel|google", options: .caseInsensitive)),
        (.lg, try! NSRegularExpression(pattern: "(^|[^a-z])lg([^a-z]|$)", options: .caseInsensitive)),
        (.oneplus, try! NSRegularExpression(pattern: "oneplus|一加", options: .caseInsensitive)),
        (.honor, try! NSRegularExpression(pattern: "honor|荣耀", options: .caseInsensitive)),
        (.motorola, try! NSRegularExpression(pattern: "motorola|摩托罗拉|moto[ _-]", options: .caseInsensitive)),
        (.sony, try! NSRegularExpression(pattern: "sony|xperia|索尼", options: .caseInsensitive)),
        (.realme, try! NSRegularExpression(pattern: "realme|真我", options: .caseInsensitive)),
        (.asus, try! NSRegularExpression(pattern: "asus|zenfone|rog phone|华硕", options: .caseInsensitive)),
        (.nothing, try! NSRegularExpression(pattern: "nothing phone", options: .caseInsensitive)),
    ]

    static func resolve(platform: String, hints: String) -> DeviceKind {
        let base = classifyBase(platform: platform, hints: hints)
        let text = platform + " " + hints
        if base == .router {
            if text.contains("wifi_capable=true") { return .wireless }
            if text.contains("wifi_capable=false") { return .wired }
            if text.contains("无线路由") { return .wireless }
            if text.contains("有线路由") || text.localizedCaseInsensitiveContains("EdgeRouter") { return .wired }
        }
        if base == .android || base == .mobile || (base == .unknown && text.localizedCaseInsensitiveContains("HarmonyOS")) {
            let range = NSRange(text.startIndex..., in: text)
            return brands.first { $0.1.firstMatch(in: text, range: range) != nil }?.0 ?? base
        }
        return base
    }

    private static func classifyBase(platform: String, hints: String) -> DeviceKind {
        let os = classify(platform)
        let hint = classify(hints)
        if os == .unknown { return hint }
        if os == .mac && [.macmini, .laptop, .imac].contains(hint) { return hint }
        if os == .linux && [.router, .nas, .android].contains(hint) { return hint }
        if hint == .cloudhost && [.linux, .server, .windows].contains(os) { return hint }
        return os
    }
}
