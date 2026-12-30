import Foundation

struct AlbumQuery: Codable, Equatable {
  enum Media: String, Codable, CaseIterable {
    case all = "全部"
    case photos = "照片"
    case videos = "视频"
    case screens = "截图"
    case recordings = "录屏"
    case live = "实况"
  }
  var media = Media.all
  var favorite = false, omitScreens = false, omitRecordings = false, missing = false
  var from: Date?, until: Date?
  var tokyo = false, noLocation = false
  var westLake = false, undated = false
  var collection: String?
  struct Nearby: Codable, Equatable {
    let latitude, longitude: Double
    var kilometers: Double = 5
    func contains(_ lat: Double, _ lon: Double) -> Bool {
      let rad = Double.pi / 180
      let a =
        pow(sin((lat - latitude) * rad / 2), 2) + cos(lat * rad) * cos(latitude * rad)
        * pow(sin((lon - longitude) * rad / 2), 2)
      return 12742 * asin(sqrt(min(1, a))) <= kilometers
    }
  }
  var nearby: Nearby?
  var summary: String {
    var parts = [media.rawValue]
    if let area = nearby { parts.append("所选拍摄点附近 \(Int(area.kilometers)) 公里") }
    if favorite { parts.append("收藏") }
    if omitScreens { parts.append("排除截图") }
    if omitRecordings { parts.append("排除录屏") }
    if tokyo { parts.append("东京中心约 30 公里") }
    if westLake { parts.append("杭州西湖约 4 公里") }
    if noLocation { parts.append("无定位") }
    if undated { parts.append("无日期") }
    if missing { parts.append("未核实") }
    if let date = from { parts.append(date.formatted(date: .numeric, time: .omitted) + " 起") }
    if let date = until {
      parts.append(date.addingTimeInterval(-1).formatted(date: .numeric, time: .omitted) + " 止")
    }
    return parts.joined(separator: " · ")
  }
  var uncertain = false

  func matches(
    video: Bool, screenshot: Bool, recording: Bool, live: Bool, starred: Bool, date: Date?,
    latitude: Double?, longitude: Double?, known: Bool
  ) -> Bool {
    if favorite && !starred || missing && known || omitScreens && screenshot
      || omitRecordings && recording
    {
      return false
    }
    if undated && date != nil { return false }
    if let area = nearby {
      guard let lat = latitude, let lon = longitude, area.contains(lat, lon) else { return false }
    }
    if westLake {
      guard let lat = latitude, let lon = longitude,
        pow((lat - 30.245) * 111, 2) + pow((lon - 120.147) * 96, 2) <= 16
      else { return false }
    }
    if noLocation && latitude != nil { return false }
    if tokyo {
      guard let lat = latitude, let lon = longitude,
        pow((lat - 35.68) * 111, 2) + pow((lon - 139.76) * 90, 2) <= 900
      else { return false }
    }
    if let start = from, date.map({ $0 >= start }) != true { return false }
    if let end = until, date.map({ $0 < end }) != true { return false }
    switch media {
    case .all: return true
    case .photos: return !video
    case .videos: return video
    case .screens: return screenshot
    case .recordings: return recording
    case .live: return live
    }
  }

  static func parse(_ input: String, now: Date = Date(), calendar c: Calendar = .current) -> Self {
    var q = Self()
    var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty, s.count <= 256 else {
      q.uncertain = true
      return q
    }
    s = s.replacingOccurrences(of: "号", with: "日").replacingOccurrences(of: "最近一周", with: "最近7天")
    func take(_ word: String) -> Bool {
      guard s.contains(word) else { return false }
      s = s.replacingOccurrences(of: word, with: "")
      return true
    }
    for prefix in ["去掉", "排除", "不要", "不含"] {
      if take(prefix + "录屏") { q.omitRecordings = true }
      if take(prefix + "截图") { q.omitScreens = true }
    }
    q.favorite = take("收藏")
    q.missing = take("上次以来") || take("未备份")
    q.tokyo = take("东京")
    q.westLake = take("杭州西湖")
    q.undated = take("无日期")
    q.noLocation = take("无定位")
    for kind in Media.allCases.dropFirst() where take(kind.rawValue) {
      if q.media != .all { q.uncertain = true }
      q.media = kind
    }
    for (label, offset) in [("今天", 0), ("昨天", -1), ("前天", -2), ("本月", 0), ("上个月", -1), ("上月", -1)]
    where take(label) {
      if q.from != nil { q.uncertain = true }
      let unit: Calendar.Component = label.hasSuffix("月") ? .month : .day
      if let start = c.dateInterval(of: unit, for: now)?.start {
        q.from = c.date(byAdding: unit, value: offset, to: start)
        q.until = c.date(byAdding: unit, value: offset + 1, to: start)
      }
      if q.from == nil || q.until == nil { q.uncertain = true }
    }
    if [q.noLocation, q.tokyo, q.westLake].filter({ $0 }).count > 1 { q.uncertain = true }
    for days in [7, 30, 90] where take("最近\(days)天") || take("近\(days)天") {
      if q.from != nil { q.uncertain = true }
      q.until = c.date(byAdding: .day, value: 1, to: c.startOfDay(for: now))
      q.from = c.date(byAdding: .day, value: 1 - days, to: c.startOfDay(for: now))
    }
    for (i, m) in ["一", "二", "三", "四", "五", "六", "七", "八", "九", "十", "十一", "十二"].enumerated()
      .reversed()
    {
      s = s.replacingOccurrences(of: m + "月", with: "\(i+1)月")
    }
    let year = c.component(.year, from: now)
    s = s.replacingOccurrences(of: "去年", with: "\(year-1)年").replacingOccurrences(
      of: "今年", with: "\(year)年")
    func number(_ unit: String) -> Int? {
      guard let r = s.range(of: "[0-9]+" + unit, options: .regularExpression) else { return nil }
      let value = Int(s[r].dropLast())
      if value == nil { q.uncertain = true }
      s.removeSubrange(r)
      return value
    }
    let y = number("年")
    let m = number("月")
    let d = number("日")
    if y != nil || m != nil || d != nil {
      let parts = DateComponents(year: y ?? year, month: m ?? 1, day: d ?? 1)
      guard q.from == nil, d == nil || m != nil, parts.isValidDate(in: c),
        let a = c.date(from: parts)
      else {
        q.uncertain = true
        return q
      }
      q.from = a
      q.until = c.date(byAdding: d != nil ? .day : m != nil ? .month : .year, value: 1, to: a)
    }
    for word in ["拍摄于", "拍摄", "拍", "的", "在", "，", ",", " ", "所有"] { _ = take(word) }
    if !s.isEmpty || q == Self() || (q.undated && q.from != nil) { q.uncertain = true }
    return q
  }
}
