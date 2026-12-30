import Foundation

@main struct BatchTests {
  @MainActor static func main() async throws {
    let files = (0..<33).map { AlbumUpload(id: "f\($0)", digest: "d\($0)", size: 10) }
    var times = AlbumTimings()
    var calls = [[String]]()
    var sends = [[String]]()
    try await AlbumBatch.upload(files + [files[0]], reserve: 5, timings: &times, check: {
      calls.append($0)
      return (15, $0.map { calls.count != 1 || $0 != "d1" })
    }, send: { sends.append($0) })
    precondition(calls.map(\.count) == [32,1,1] && sends == [["f1"]] && times.submittedBytes == 10)
    for mode in 0...4 {
      var attempts = 0
      do {
        try await AlbumBatch.upload(Array(files.prefix(2)), reserve: 5, timings: &times, check: { _ in
          if mode == 0 { return (24,[false,false]) }
          if mode == 1 { return (25,[true]) }
          if mode == 4 { throw CancellationError() }
          return (25,[attempts > 0,false])
        }, send: { _ in
          attempts += 1
          if mode == 2 { throw AlbumError.network }
        })
        fatalError("unverified success")
      } catch AlbumError.space where mode == 0 {}
        catch AlbumError.disconnected where mode == 1 {}
        catch AlbumError.network where mode == 2 {}
        catch AlbumError.unavailable where mode == 3 {}
        catch is CancellationError where mode == 4 {}
      precondition(attempts == ((mode == 2 || mode == 3) ? 1 : 0))
    }
    precondition((0...4).map(AlbumBatch.pollDelay) == [80,160,320,500,500].map { UInt64($0)*1000000 })
    print("album batch checks passed")
  }
}
