import CryptoKit
import Foundation
import Photos

func albumDigest(_ value: String) -> String {
  SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
}

enum AlbumError: Error { case disconnected, permission, changed, unavailable, space, network }

struct Destination {
  let root: URL
  let node: String
  let cert: String
  var pin: String { albumDigest(root.lastPathComponent + "/" + node + "/" + cert) }
}

struct AlbumItem: Identifiable, Codable {
  let id: String
  let version: Double
  let date: Date?
  let video, screen, recording, live, favorite: Bool
  let lat, lon: Double?
  let stamp: String
  init(_ a: PHAsset) {
    id = a.localIdentifier
    version = a.modificationDate?.timeIntervalSince1970 ?? 0
    stamp = albumDigest(id + "/" + String(version))
    date = a.creationDate
    video = a.mediaType == .video
    screen = a.mediaSubtypes.contains(.photoScreenshot)
    recording = a.mediaSubtypes.contains(.videoScreenRecording)
    live = a.mediaSubtypes.contains(.photoLive)
    favorite = a.isFavorite
    lat = a.location?.coordinate.latitude
    lon = a.location?.coordinate.longitude
  }
  func matches(_ q: AlbumQuery, known: Bool) -> Bool {
    q.matches(
      video: video, screenshot: screen, recording: recording, live: live, starred: favorite,
      date: date, latitude: lat, longitude: lon, known: known)
  }
  func asset() -> PHAsset? {
    guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
      !a.isHidden, AlbumItem(a).version == version
    else { return nil }
    return a
  }
}

struct AlbumPolicy: Codable {
  var stopAt: Date?
  static func todayEnd(_ now: Date = Date(), calendar: Calendar = .current) -> Date? {
    calendar.dateInterval(of: .day, for: now)?.end
  }
  func active(at now: Date = Date()) -> Bool { stopAt.map { now < $0 } ?? true }
  var approval = UUID().uuidString
  var cloud = false, power = false, pairs = true
  static func permitsBackup(
    connected: Bool, wifi: Bool, cellular: Bool, expensive: Bool, constrained: Bool
  ) -> Bool {
    connected && wifi && !cellular && !expensive && !constrained
  }
  var filter = AlbumQuery()
  var limited: Set<String>?
  var pin = ""
}
struct AlbumJob: Codable {
  var retries = 0
  var task = UUID().uuidString
  var automatic = false
  var policy: AlbumPolicy
  var items: [AlbumItem]
  var failed = [AlbumItem]()
  var total: Int
  var bytes: Int64 = 0
}
struct AlbumReceipt: Codable {
  var hashes: [String]
  var bytes: Int64
  var time: Date
  var resources: [AlbumResource]?
}

struct AlbumResource: Codable {
  let role: Int
  let size: Int64
  let digest: String
}
