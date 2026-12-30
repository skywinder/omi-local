import Foundation

enum ClaimLanguage: String, Sendable {
  case en, ru

  init(_ code: String?) { self = code?.lowercased().prefix(2) == "ru" ? .ru : .en }
  func text(_ english: String, _ russian: String) -> String { self == .ru ? russian : english }
  var title: String { text("Claim review", "Проверка утверждений") }
  var review: String { text("Compare statements", "Сравнить высказывания") }
  var expired: String {
    text("These statements are no longer available.", "Эти высказывания больше недоступны.")
  }
  var alert: String {
    text("Two statements may differ. Open to compare.", "Возможно расхождение. Откройте для сравнения.")
  }
}

enum ClaimMode: String, Codable, Sendable {
  case numbers, apple

  func name(_ language: ClaimLanguage) -> String {
    switch self {
    case .numbers: language.text("Local number comparison", "Локальное сравнение чисел")
    case .apple: language.text("Apple on-device model", "Модель Apple на устройстве")
    }
  }
}

struct ClaimQuote: Hashable, Codable, Sendable {
  enum Source: Hashable, Codable, Sendable {
    case live(milliseconds: Int)
    case reference(String)
  }

  let text: String
  let source: Source

  var valid: Bool {
    guard Self.valid(text, limit: 768) else { return false }
    switch source {
    case .live(let time): return (0...86_400_000).contains(time)
    case .reference(let label): return Self.valid(label, limit: 160)
    }
  }

  static func valid(_ value: String, limit: Int) -> Bool {
    !value.utf8.isEmpty && value.utf8.count <= limit &&
      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
      value.rangeOfCharacter(from: .controlCharacters) == nil &&
      value.rangeOfCharacter(from: CharacterSet(charactersIn: "\u{202a}"..."\u{202e}")) == nil
  }

  var location: String {
    switch source {
    case .reference(let label): return label
    case .live(let milliseconds):
      let seconds = milliseconds / 1000
      if seconds < 3600 { return String(format: "%02d:%02d", seconds / 60, seconds % 60) }
      return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
  }
}

// No API for generated verdicts, links or explanations. Both quotes come from
// the host; the model can only select a pair and point to literal differences.
struct ClaimCard: Identifiable, Codable, Equatable, Sendable {
  let id: UUID
  let mode: ClaimMode
  let current: ClaimQuote
  let earlier: ClaimQuote
  let currentTerm: String
  let earlierTerm: String

  var valid: Bool {
    guard case .live(let when) = current.source, current.valid, earlier.valid,
          ClaimQuote.valid(currentTerm, limit: 96), ClaimQuote.valid(earlierTerm, limit: 96),
          current.text.contains(currentTerm), earlier.text.contains(earlierTerm),
          currentTerm.lowercased() != earlierTerm.lowercased() else { return false }
    if case .live(let before) = earlier.source, before >= when { return false }
    return current.text != earlier.text
  }
}

// Only a foreground action can request this payload. Notification content and
// WatchConnectivity requests contain an opaque, per-card handle and no quotes.
enum ClaimWire {
  static let category = "org.omilocal.next.claim-review.v1"
  static let open = category + ".open"
  static let key = category + ".id"
  static let result = category + ".card"

  static func identifier(_ id: UUID) -> String { category + "." + id.uuidString }

  static func request(_ id: UUID) -> [String: Any] { [key: id.uuidString] }

  static func requestedID(_ message: [String: Any]) -> UUID? {
    guard message.count == 1, let raw = message[key] as? String else { return nil }
    return UUID(uuidString: raw)
  }

  static func encode(_ card: ClaimCard) -> [String: Any] {
    guard card.valid, let data = try? JSONEncoder().encode(card), data.count <= 8192 else { return [:] }
    return [result: data]
  }

  static func decode(_ message: [String: Any], expected: UUID) -> ClaimCard? {
    guard message.count == 1, let data = message[result] as? Data, data.count <= 8192,
          let card = try? JSONDecoder().decode(ClaimCard.self, from: data),
          card.id == expected, card.valid else { return nil }
    return card
  }
}
