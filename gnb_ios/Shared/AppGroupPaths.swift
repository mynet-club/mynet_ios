import Foundation

enum AppGroupPaths {
    static let groupIdentifier = "group.club.mynet.ios"
    static let tunnelBundleIdentifier = "club.mynet.gnb.tunnel"

    static var containerURL: URL {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else {
            fatalError("App Group container '\(groupIdentifier)' is not configured in Entitlements.")
        }
        return url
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

    static func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: confDirURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: runDirURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: logsDirURL, withIntermediateDirectories: true)
    }
}
