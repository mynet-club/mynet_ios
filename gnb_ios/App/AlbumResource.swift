import CryptoKit
import Foundation
import Network
import Photos

// PhotoKit may supply a video in many chunks. Keep only the hash and the
// current chunk in memory. Inspection uses the same reader with no file.
final class AlbumReader: @unchecked Sendable {
  private let lock = NSLock()
  private var request: PHAssetResourceDataRequestID?
  private var failure: Error?
  private var hash = SHA256()
  private var bytes: Int64 = 0
  private let manager = PHAssetResourceManager.default()
  private var completed = false

  private func stop(_ reason: Error) {
    lock.lock()
    guard !completed, failure == nil else {
      lock.unlock()
      return
    }
    failure = reason
    let id = request
    lock.unlock()
    if let id = id { manager.cancelDataRequest(id) }
  }
  private func register(_ id: PHAssetResourceDataRequestID) {
    lock.lock()
    request = id
    let cancel = !completed && failure != nil
    lock.unlock()
    if cancel { manager.cancelDataRequest(id) }
  }
  private func accept(_ data: Data, output: FileHandle?) {
    lock.lock()
    guard !completed, failure == nil else {
      lock.unlock()
      return
    }
    do {
      try output?.write(contentsOf: data)
      hash.update(data: data)
      bytes += Int64(data.count)
      lock.unlock()
    } catch {
      lock.unlock()
      stop(AlbumError.space)
    }
  }
  private func finish(_ role: Int, error: Error?) -> Result<AlbumResource, Error> {
    lock.lock()
    defer { lock.unlock() }
    completed = true
    if let error = failure ?? error { return .failure(error) }
    if bytes == 0 { return .failure(AlbumError.unavailable) }
    return .success(
      AlbumResource(
        role: role, size: bytes, digest: hash.finalize().map { String(format: "%02x", $0) }.joined()
      ))
  }
  func read(_ resource: PHAssetResource, file: URL?, policy: AlbumPolicy, monitor: NWPathMonitor)
    async throws -> AlbumResource
  {
    try Task.checkCancellation()
    let opts = PHAssetResourceRequestOptions()
    opts.isNetworkAccessAllowed = policy.cloud
    if policy.cloud && !policy.allows(monitor.currentPath) { throw AlbumError.network }
    var writer: FileHandle?
    if let file = file {
      guard
        FileManager.default.createFile(
          atPath: file.path, contents: nil,
          attributes: [
            .posixPermissions: 0o600,
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
          ])
      else { throw AlbumError.space }
      writer = try FileHandle(forWritingTo: file)
    }
    let output = writer
    defer { try? output?.close() }
    return try await withTaskCancellationHandler(
      operation: {
        try await withCheckedThrowingContinuation { continuation in
          let id = manager.requestData(
            for: resource, options: opts,
            dataReceivedHandler: { data in
              if policy.cloud && !policy.allows(monitor.currentPath) {
                self.stop(AlbumError.network)
                return
              }
              self.accept(data, output: output)
            },
            completionHandler: { error in
              continuation.resume(with: self.finish(resource.type.rawValue, error: error))
            })
          register(id)
        }
      }, onCancel: { self.stop(CancellationError()) })
  }
}

extension AlbumPolicy {
  func allows(_ path: NWPath) -> Bool {
    Self.permitsBackup(
      connected: path.status == .satisfied, wifi: path.usesInterfaceType(.wifi),
      cellular: path.usesInterfaceType(.cellular), expensive: path.isExpensive,
      constrained: path.isConstrained)
  }
}
extension AlbumItem {
  func resources(_ policy: AlbumPolicy) throws -> [PHAssetResource] {
    guard let a = asset() else { throw AlbumError.permission }
    let list = PHAssetResource.assetResources(for: a).filter {
      [.photo, .video, .fullSizePhoto, .fullSizeVideo, .alternatePhoto].contains($0.type)
        || (policy.pairs && [.pairedVideo, .fullSizePairedVideo].contains($0.type))
    }
    guard
      list.contains(where: { [.photo, .video, .fullSizePhoto, .fullSizeVideo].contains($0.type) }),
      !live || !policy.pairs
        || list.contains(where: { [.pairedVideo, .fullSizePairedVideo].contains($0.type) })
    else { throw AlbumError.unavailable }
    return list
  }
}
