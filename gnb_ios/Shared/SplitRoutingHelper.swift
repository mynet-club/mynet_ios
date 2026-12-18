import Foundation

enum SplitRoutingHelper {
    private static let baseURL = "https://ctl.mynet.club/d/plugins/mp"
    private static let refreshInterval: TimeInterval = 24 * 3600
    static let maxExcludeCidrs = 2500

    private static let chinaTimezones: Set<String> = [
        "Asia/Shanghai",
        "Asia/Urumqi",
        "Asia/Chongqing",
        "Asia/Harbin",
        "Asia/Kashgar",
    ]

    static func detectRegion() -> String {
        var iso = ""
        if #available(iOS 16.0, *) {
            iso = Locale.current.region?.identifier.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        } else {
            iso = Locale.current.regionCode?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        }
        if iso == "cn" { return "domestic" }
        if iso.count == 2 { return "international" }
        return chinaTimezones.contains(TimeZone.current.identifier) ? "domestic" : "international"
    }

    static func parseCidrLines(_ text: String, maxCount: Int = maxExcludeCidrs) -> [(network: String, prefix: Int)] {
        var out: [(network: String, prefix: Int)] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.components(separatedBy: "#").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if line.isEmpty { continue }
            let parts = line.split(separator: "/", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let prefix = Int(parts[1]), prefix >= 1, prefix <= 32 else { continue }
            guard let net = GnbIPv4.maskNetwork(ip: parts[0], prefix: prefix) else { continue }
            out.append((net, prefix))
        }
        out.sort { $0.prefix < $1.prefix }
        if out.count > maxCount {
            out.removeLast(out.count - maxCount)
        }
        return out
    }

    static func loadBypassCidrs(region: String) -> [(network: String, prefix: Int)] {
        let fileName = region == "international" ? "interip.txt" : "chinaip.txt"
        let cacheFile = AppGroupPaths.proxyDirURL.appendingPathComponent(fileName)
        scheduleBackgroundRefreshIfStale(cacheFile: cacheFile, fileName: fileName)

        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: cacheFile.path),
           let size = attrs[.size] as? NSNumber, size.intValue > 1024,
           let text = try? String(contentsOf: cacheFile, encoding: .utf8) {
            let parsed = parseCidrLines(text)
            if !parsed.isEmpty { return parsed }
        }

        let resName = (fileName as NSString).deletingPathExtension
        let resExt = (fileName as NSString).pathExtension
        if let url = Bundle.main.url(forResource: resName, withExtension: resExt)
            ?? Bundle.main.url(forResource: resName, withExtension: resExt, subdirectory: "Resources"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return parseCidrLines(text)
        }
        return []
    }

    private static func scheduleBackgroundRefreshIfStale(cacheFile: URL, fileName: String) {
        let now = Date().timeIntervalSince1970
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheFile.path),
           let mod = attrs[.modificationDate] as? Date,
           now - mod.timeIntervalSince1970 < refreshInterval {
            return
        }
        guard let url = URL(string: "\(baseURL)/\(fileName)") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        DispatchQueue.global(qos: .utility).async {
            URLSession.shared.dataTask(with: req) { data, response, _ in
                guard let data,
                      let http = response as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      let text = String(data: data, encoding: .utf8) else { return }
                let parsed = parseCidrLines(text)
                guard parsed.count >= 1000 else { return }
                let fm = FileManager.default
                try? fm.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                let tmp = cacheFile.deletingLastPathComponent().appendingPathComponent("\(fileName).tmp")
                if (try? text.write(to: tmp, atomically: true, encoding: .utf8)) != nil {
                    _ = try? fm.replaceItemAt(cacheFile, withItemAt: tmp)
                }
            }.resume()
        }
    }
}
