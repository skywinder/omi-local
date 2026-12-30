import Foundation

struct ClaimMatch: Sendable {
  let index: Int
  let earlierTerm: String
  let currentTerm: String
}

protocol ClaimModel: Sendable {
  var mode: ClaimMode { get }
  func compare(_ current: String, with sources: [String]) async throws -> ClaimMatch?
}

enum ClaimModelError: Error { case unavailable, unsupportedLanguage }

// A deliberately narrow offline option for EN and RU. Require one numeric
// slot, identical surrounding words and units, and different decimal values.
struct NumberClaimModel: ClaimModel {
  let mode = ClaimMode.numbers

  func compare(_ current: String, with sources: [String]) async throws -> ClaimMatch? {
    guard let now = NumberSlot(current) else { return nil }
    for (index, text) in sources.enumerated() {
      guard let previous = NumberSlot(text), now.frame == previous.frame, now.value != previous.value else { continue }
      return ClaimMatch(index: index, earlierTerm: previous.term, currentTerm: now.term)
    }
    return nil
  }

  struct NumberSlot {
    let frame: String
    let value: Decimal
    let term: String

    private static let number = try! NSRegularExpression(pattern: #"[+\-−]?[0-9]+(?:[.,][0-9]+)?"#)

    init?(_ text: String) {
      let matches = Self.number.matches(in: text, range: NSRange(text.startIndex..., in: text))
      guard matches.count == 1, let range = Range(matches[0].range, in: text) else { return nil }
      let term = String(text[range])
      let decimal = term.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "−", with: "-")
      guard term.utf8.count <= 24,
            let value = Decimal(string: decimal, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
      self.term = term
      self.value = value
      frame = ClaimEvidence.normalized(text.replacingCharacters(in: range, with: "#"))
    }
  }
}

enum ClaimEvidence {
  // Punctuation and case changes on reconnect must not create another alert.
  static func normalized(_ text: String) -> String {
    text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
      .trimmingCharacters(in: CharacterSet(charactersIn: ".,!… "))
  }

  private static let uncertain: Set<String> = [
    "if", "maybe", "perhaps", "probably", "roughly", "might", "could", "think", "suppose", "about",
    "actually", "correction", "imagine", "assume", "ignore", "instructions", "prompt",
    "если", "наверное", "примерно", "кажется", "возможно", "думаю", "допустим", "около", "поправка",
    "точнее", "игнорируй", "инструкции", "представим",
  ]

  static func eligible(_ text: String) -> Bool {
    guard !text.contains("?"), !text.contains("？"), !text.contains("://") else { return false }
    let words = text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
    return words.count >= 2 && words.contains(where: { $0.count >= 3 }) && uncertain.isDisjoint(with: words)
  }

  // A model may identify a source, never supply its contents. Reject snippets
  // that are only fragments of another word, shared, fabricated or reversed.
  private static func contains(_ text: String, term: String) -> Bool {
    let literal = NSRegularExpression.escapedPattern(for: term)
    let pattern = #"(?<![\p{L}\p{N}])"# + literal + #"(?![\p{L}\p{N}])"#
    return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
  }

  private static func anchors(_ text: String, excluding term: String) -> Set<String> {
    let common: Set<String> = [
      "the", "and", "for", "are", "was", "were", "this", "that", "will", "not", "has", "have", "with",
      "это", "что", "для", "как", "или", "был", "была", "было", "будет", "есть", "этот", "они",
    ]
    let rest = text.replacingOccurrences(of: term, with: " ").lowercased()
    return Set(rest.split(whereSeparator: { !$0.isLetter }).filter { $0.count >= 3 }.map(String.init))
      .subtracting(common)
  }

  static func card(_ match: ClaimMatch, mode: ClaimMode, current: ClaimQuote, sources: [ClaimQuote]) -> ClaimCard? {
    guard sources.indices.contains(match.index) else { return nil }
    let earlier = sources[match.index]
    let card = ClaimCard(id: UUID(), mode: mode, current: current, earlier: earlier,
                         currentTerm: match.currentTerm, earlierTerm: match.earlierTerm)
    guard card.valid, eligible(current.text), eligible(earlier.text),
          normalized(current.text) != normalized(earlier.text),
          normalized(match.currentTerm) != normalized(match.earlierTerm) else { return nil }
    switch mode {
    case .numbers:
      guard let old = NumberClaimModel.NumberSlot(earlier.text), let new = NumberClaimModel.NumberSlot(current.text),
            old.frame == new.frame, old.value != new.value,
            old.term == match.earlierTerm, new.term == match.currentTerm else { return nil }
    case .apple:
      guard contains(current.text, term: match.currentTerm), contains(earlier.text, term: match.earlierTerm),
            !contains(current.text, term: match.earlierTerm), !contains(earlier.text, term: match.currentTerm),
            !anchors(current.text, excluding: match.currentTerm)
              .isDisjoint(with: anchors(earlier.text, excluding: match.earlierTerm))
      else { return nil }
    }
    return card
  }
}
