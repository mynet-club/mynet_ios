import Foundation

@main struct TestAlbumQuery {
  static func main() {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Asia/Tokyo")!
    let now = c.date(from: DateComponents(year: 2026, month: 1, day: 2))!
    let q = AlbumQuery.parse("去年十月在东京拍的视频，去掉录屏", now: now, calendar: c)
    precondition(!q.uncertain && q.tokyo && q.media == .videos && q.omitRecordings)
    func matches(_ date: Date?, _ recording: Bool = false, _ lat: Double? = 35.68) -> Bool {
      q.matches(
        video: true, screenshot: false, recording: recording, live: false, starred: false,
        date: date, latitude: lat, longitude: 139.76, known: false)
    }
    let a = c.date(from: DateComponents(year: 2025, month: 10, day: 1))!
    precondition(matches(a) && !matches(a.addingTimeInterval(-1)))
    precondition(!matches(c.date(byAdding: .month, value: 1, to: a)) && !matches(nil))
    precondition(!matches(a, true) && !matches(a, false, nil))
    for s in ["春节", "拍摄于西湖", "画面中有湖", "2026年2月30日", "删除视频", "https://example.org", ""] {
      precondition(AlbumQuery.parse(s, now: now, calendar: c).uncertain)
    }
    let recent = AlbumQuery.parse("最近7天收藏照片", now: now, calendar: c)
    precondition(recent.from == c.date(byAdding: .day, value: -6, to: now) && recent.favorite)
    let prior = AlbumQuery.parse("上个月的视频", now: now, calendar: c)
    precondition(prior.from == c.date(from: DateComponents(year: 2025, month: 12, day: 1)))
    precondition(prior.until == c.date(from: DateComponents(year: 2026, month: 1, day: 1)))
    precondition(AlbumQuery.parse("昨天的照片", now: now, calendar: c).until == now)
    precondition(AlbumQuery.parse("昨天今天").uncertain)
    precondition(AlbumQuery.parse("东京无定位").uncertain)
    precondition(AlbumQuery.parse(String(repeating: "9", count: 40) + "年照片").uncertain)
    let area = AlbumQuery.Nearby(latitude: 0, longitude: 179.99)
    precondition(area.contains(0, -179.99) && !area.contains(0, 179.80))
    let start = Date()
    let result = (0..<10000).filter { matches(a, $0 % 2 == 0) }
    precondition(result.count == 5000)
    print("AlbumQuery passed. 10000 metadata matches in", Date().timeIntervalSince(start))
  }
}
