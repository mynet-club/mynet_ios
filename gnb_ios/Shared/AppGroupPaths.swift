import Foundation

enum AppGroupPaths {
    static let groupIdentifier = "group.club.mynet.ios"
    static let tunnelBundleIdentifier = "club.mynet.gnb.tunnel"

    static let containerURL: URL = {
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) {
            return url
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("mynet_group", isDirectory: true)
    }()

    static var homeURL: URL {
        containerURL.appendingPathComponent("mynet", isDirectory: true)
    }

    static var confDirURL: URL {
        containerURL.appendingPathComponent("conf", isDirectory: true)
    }

    static var runDirURL: URL {
        containerURL.appendingPathComponent("run", isDirectory: true)
    }

    static var logsDirURL: URL {
        runDirURL.appendingPathComponent("logs", isDirectory: true)
    }

    static var stdLogURL: URL {
        logsDirURL.appendingPathComponent("std.log", isDirectory: false)
    }

    static var statusJSONURL: URL {
        runDirURL.appendingPathComponent("status.json", isDirectory: false)
    }

    static var peersJSONURL: URL {
        runDirURL.appendingPathComponent("peers.json", isDirectory: false)
    }

    static var lastErrorURL: URL {
        runDirURL.appendingPathComponent("last_error.txt", isDirectory: false)
    }

    static var localConfDirURL: URL {
        homeURL.appendingPathComponent("conf/local", isDirectory: true)
    }

    static var proxyDirURL: URL {
        homeURL.appendingPathComponent("var/proxy", isDirectory: true)
    }

    static func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        for dir in [confDirURL, runDirURL, logsDirURL, homeURL, localConfDirURL, proxyDirURL] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
