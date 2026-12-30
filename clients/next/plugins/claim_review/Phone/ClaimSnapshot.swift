import Foundation

struct ClaimLine: Hashable, Sendable {
  let key: Int
  let quote: ClaimQuote

  init(key: Int, text: String, milliseconds: Int) {
    self.key = key
    self.quote = ClaimQuote(text: text, source: .live(milliseconds: milliseconds))
  }
}

// Flutter supplies a bounded replacement window. An empty window withdraws
// earlier text. A revision belongs to one opt-in and cannot revive a closed feed.
struct ClaimSnapshot {
  static let limit = 16

  let feed: UUID
  let revision: Int
  let lines: [ClaimLine]

  init?(arguments: Any?) {
    guard let args = arguments as? [String: Any],
          let token = args["feed"] as? String, let feed = UUID(uuidString: token),
          let revision = Self.integer(args["revision"]), revision > 0,
          let rows = args["lines"] as? [[String: Any]], rows.count <= Self.limit else { return nil }
    var seen = Set<Int>()
    var lines = [ClaimLine]()
    for row in rows {
      guard let key = Self.integer(row["key"]), key > 0, seen.insert(key).inserted,
            let final = row["final"] as? NSNumber, CFGetTypeID(final) == CFBooleanGetTypeID(),
            let time = Self.integer(row["ms"]), let text = row["text"] as? String else { return nil }
      guard final.boolValue else { continue }
      let line = ClaimLine(key: key, text: text, milliseconds: time)
      if line.quote.valid { lines.append(line) }
    }
    self.feed = feed
    self.revision = revision
    self.lines = lines
  }

  private static func integer(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          number.doubleValue.isFinite, number.doubleValue == Double(number.intValue) else { return nil }
    return number.intValue
  }
}
