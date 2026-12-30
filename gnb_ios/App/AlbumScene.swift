import Photos
import UIKit
import Vision

enum AlbumScene: String, CaseIterable {
  case lake = "湖泊"
  case mountain = "山景"
  case beach = "海滩"
  case cat = "猫"
  case dog = "狗"
  case food = "食物"
  var labels: Set<String> {
    switch self {
    case .lake: return ["lake", "pond"]
    case .mountain: return ["mountain", "mountain_range"]
    case .beach: return ["beach", "seashore"]
    case .cat: return ["cat", "kitten"]
    case .dog: return ["dog", "puppy"]
    case .food: return ["food", "meal", "dish"]
    }
  }
}

// Requests only a local thumbnail. Neither location nor original data is sent to a service.
actor AlbumScenes {
  static let shared = AlbumScenes()
  func score(_ item: AlbumItem, _ scene: AlbumScene, pin: String) async throws -> Float? {
    guard let asset = item.asset() else { return nil }
    let key = pin + "/vision/1/" + item.stamp
    let store = AlbumStore.shared
    var labels = try await store.read(key, [String: Float].self)
    if labels == nil {
      let options = PHImageRequestOptions()
      options.isNetworkAccessAllowed = false
      options.deliveryMode = .highQualityFormat
      options.isSynchronous = true
      var image: CGImage?
      PHImageManager.default().requestImage(
        for: asset, targetSize: CGSize(width: 384, height: 384), contentMode: .aspectFit,
        options: options
      ) { img, _ in image = img?.cgImage }
      guard let image = image else { return nil }
      let request = VNClassifyImageRequest()
      request.revision = VNClassifyImageRequestRevision1
      try VNImageRequestHandler(cgImage: image).perform([request])
      var result = [String: Float]()
      for observation in request.results ?? [] where observation.confidence >= 0.12 {
        result[observation.identifier.lowercased()] = observation.confidence
      }
      try Task.checkCancellation()
      if !pin.isEmpty && PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized {
        try await store.put(key, result)
      }
      labels = result
    }
    return scene.labels.compactMap { labels?[$0] }.max() ?? 0
  }
}
