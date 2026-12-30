import Foundation

// All waits are released by the test, never by a service, clock or device.
private actor Gate {
  private var entered = false
  private var entry: CheckedContinuation<Void, Never>?
  private var exit: CheckedContinuation<Void, Never>?

  func pause() async {
    entered = true
    entry?.resume()
    await withCheckedContinuation { exit = $0 }
  }

  func wait() async {
    if !entered { await withCheckedContinuation { entry = $0 } }
  }

  func resume() { exit?.resume() }
}

@MainActor
private final class Alerts: ClaimAlerts {
  var grants = true
  var requests = 0
  var posts = [UUID]()
  var delivered = Set<UUID>()
  var authorization: Gate?
  var posting: Gate?
  var fails = false

  func requestPermission() async -> Bool {
    requests += 1
    await authorization?.pause()
    return grants
  }

  func post(id: UUID, language: ClaimLanguage) async throws {
    posts.append(id)
    await posting?.pause()
    if fails { throw ClaimModelError.unavailable }
    delivered.insert(id)
  }

  func remove(_ ids: [UUID]) { delivered.subtract(ids) }
}

private struct StubModel: ClaimModel {
  let mode = ClaimMode.apple
  var gate: Gate?
  var error: ClaimModelError?
  func compare(_ current: String, with sources: [String]) async throws -> ClaimMatch? {
    await gate?.pause()
    if let error { throw error }
    return ClaimMatch(index: 0, earlierTerm: "Friday", currentTerm: "Monday")
  }
}

@main
@MainActor
enum ClaimReviewTests {
  private typealias Row = [String: Any]
  private static let dayA = "The museum opens on Friday."
  private static let dayB = "The museum opens on Monday."
  private static let first = "The hall seats 40 people."
  private static let second = "The hall seats 60 people."

  private static func row(_ id: Int, _ text: String, final: Bool = true) -> Row {
    ["key": id, "text": text, "ms": id * 1000, "final": final]
  }

  private static func snapshot(_ feed: UUID, _ revision: Int, _ rows: [Row]) -> ClaimSnapshot {
    ClaimSnapshot(arguments: ["feed": feed.uuidString, "revision": revision, "lines": rows])!
  }

  private static func optInAndWatch() async {
    let sink = Alerts()
    let session = ClaimReviewSession(sink: sink)
    let rows = [row(1, first), row(2, second)]
    let peer = URL(fileURLWithPath: "/synthetic/a")
    await session.setNotifications(true)
    session.allowWatch(peer)
    await session.receive(snapshot(UUID(), 1, rows))
    precondition(session.feed == nil && !session.watchEnabled && session.cards.isEmpty && sink.requests == 0)
    session.configure(NumberClaimModel())
    let feed = session.feed!
    await session.receive(snapshot(feed, 1, [rows[0], row(2, second, final: false)]))
    precondition(session.cards.isEmpty)
    await session.receive(snapshot(feed, 2, rows))
    precondition(session.cards.count == 1 && sink.posts.isEmpty && sink.requests == 0)
    let unshared = session.cards[0]
    precondition(unshared.earlier.text == first && unshared.current.text == second)
    precondition(unshared.earlierTerm == "40" && unshared.currentTerm == "60")
    sink.grants = false
    await session.setNotifications(true)
    precondition(session.alerts == .denied && sink.requests == 1)
    sink.grants = true
    await session.setNotifications(true)
    session.allowWatch(peer)
    precondition(session.reply(to: ClaimWire.request(unshared.id), peer: peer).isEmpty)
    let update = rows + [row(3, "The hall seats 80 people.")]
    await session.receive(snapshot(feed, 3, update))
    let id = session.cards[0].id
    precondition(sink.posts == [id] && sink.delivered == [id])
    let request = ClaimWire.request(id)
    precondition(request.count == 1 && request[ClaimWire.key] as? String == id.uuidString)
    precondition(session.reply(to: request, peer: nil).isEmpty)
    precondition(session.reply(to: request, peer: URL(fileURLWithPath: "/synthetic/b")).isEmpty)
    precondition(session.reply(to: ["request": id.uuidString], peer: peer).isEmpty)
    let reply = session.reply(to: request, peer: peer)
    precondition(ClaimWire.decode(reply, expected: id) == session.cards.first)
    precondition(ClaimWire.decode(reply, expected: UUID()) == nil)
    precondition(ClaimWire.decode([ClaimWire.result: Data(count: 8193)], expected: id) == nil)
    session.allowWatch(nil)
    precondition(session.reply(to: request, peer: peer).isEmpty)
    await session.receive(snapshot(feed, 2, []))
    precondition(session.card(id) != nil)
    await session.receive(snapshot(feed, 4, rows))
    precondition(session.card(id) == nil && sink.delivered.isEmpty)
    session.configure(nil)
    precondition(session.cards.isEmpty && !session.watchEnabled && session.alerts == .off)
    session.configure(NumberClaimModel())
    await session.receive(snapshot(feed, 5, rows))
    precondition(session.cards.isEmpty)
  }

  private static func referencesAndNoise() async throws {
    let sink = Alerts()
    let reference = ClaimQuote(text: "В зале 20 мест.", source: .reference("Пример · § 2"))
    let session = ClaimReviewSession(sink: sink, references: [reference])
    session.configure(NumberClaimModel())
    let feed = session.feed!
    for (index, line) in [
      "В зале 20,00 мест.", "В зале 21 место?", "В зале примерно 25 мест.", "На улице 25 мест.",
      "В зале 25 столов.", "В зале 20 или 25 мест.", "В зале 25 мест?", "В зале 20 мест.",
    ].enumerated() {
      await session.receive(snapshot(feed, index + 1, [row(index + 1, line)]))
      precondition(session.cards.isEmpty)
    }
    await session.receive(snapshot(feed, 10, [row(10, "В зале 25 мест.")]))
    precondition(session.cards.count == 1 && session.cards[0].earlier == reference)
    precondition(session.cards[0].earlier.location(.ru) == "Пример · § 2")
    precondition(session.cards[0].current.location(.en) == "00:00:10")
    let unavailable = AppleClaimModel()
    precondition(!AppleClaimModel.available) // macOS test binary has no model access.
    do {
      _ = try await unavailable.compare(dayB, with: [dayA])
      preconditionFailure("Unavailable model must abstain")
    } catch ClaimModelError.unavailable {}
    session.configure(StubModel(error: .unsupportedLanguage))
    await session.receive(snapshot(session.feed!, 1, [row(1, dayA), row(2, dayB)]))
    precondition(session.issue == .unsupportedLanguage && session.cards.isEmpty && sink.posts.isEmpty)
  }

  private static func verifyEvidence() {
    let current = ClaimQuote(text: dayB, source: .live(milliseconds: 2000))
    let source = ClaimQuote(text: dayA, source: .live(milliseconds: 1000))
    func accept(_ old: String, _ new: String, index: Int = 0, earlier: ClaimQuote = source) -> Bool {
      ClaimEvidence.card(ClaimMatch(index: index, earlierTerm: old, currentTerm: new),
                         mode: .apple, current: current, sources: [earlier]) != nil
    }
    precondition(accept("Friday", "Monday"))
    precondition(!accept("Friday", "Monday", index: -1))
    precondition(!accept("Friday", "Monday", index: 1))
    precondition(!accept("", "Monday") && !accept("Friday", "invented"))
    precondition(!accept("Monday", "Friday") && !accept("Fri", "Mon"))
    precondition(!accept("museum", "Monday") && !accept("Friday", "museum"))
    precondition(!accept("Friday", "Monday", earlier: ClaimQuote(text: dayA, source: .live(milliseconds: 3000))))
    precondition(!accept("Friday", "Monday", earlier: ClaimQuote(text: "The picnic is Friday.",
                                                               source: .reference("Synthetic"))))
    precondition(!accept("Friday", "Monday", earlier: ClaimQuote(text: dayA, source: .reference(""))))
    precondition(ClaimLanguage(nil) == .en && ClaimLanguage("ru-RU") == .ru && ClaimLanguage("de") == .en)
    precondition(ClaimLanguage.ru.alert != ClaimLanguage.en.alert)
  }

  private static func deduplicationAndRetraction() async {
    let sink = Alerts()
    var time = Date(timeIntervalSince1970: 1000)
    let session = ClaimReviewSession(sink: sink, now: { time })
    session.configure(NumberClaimModel())
    await session.setNotifications(true)
    let feed = session.feed!
    let rows = [row(1, first), row(2, second)]
    await session.receive(snapshot(feed, 1, rows))
    await session.receive(snapshot(feed, 2, rows))
    await session.receive(snapshot(feed, 3, rows + [row(3, "THE HALL   SEATS 40 PEOPLE!")]))
    precondition(sink.posts.count == 1 && session.cards.count == 1)
    await session.receive(snapshot(feed, 4, rows + [row(3, "The hall seats 70 people.")]))
    precondition(sink.posts.count == 1 && session.cards.count == 2)
    time.addTimeInterval(31)
    await session.receive(snapshot(feed, 5, [row(4, second), row(5, first)]))
    precondition(sink.posts.count == 1 && session.cards.isEmpty)
    await session.receive(snapshot(feed, 6, [row(4, second), row(5, "The hall seats 75 people.")]))
    precondition(sink.posts.count == 2 && session.cards.count == 1)
    let id = session.cards[0].id
    time.addTimeInterval(601)
    precondition(session.card(id) == nil)
    await session.receive(snapshot(feed, 7, rows))
    precondition(sink.posts.count == 3)
    await session.receive(snapshot(feed, 8, []))
    precondition(session.cards.isEmpty && sink.delivered.isEmpty)
  }

  private static func races() async {
    let sink = Alerts()
    let session = ClaimReviewSession(sink: sink)
    let gate = Gate()
    session.configure(StubModel(gate: gate))
    await session.setNotifications(true)
    let feed = session.feed!
    let rows = [row(1, dayA), row(2, dayB)]
    let waiting = Task { await session.receive(snapshot(feed, 1, rows)) }
    await gate.wait()
    await session.receive(snapshot(feed, 2, [rows[0]]))
    await gate.resume()
    await waiting.value
    precondition(sink.posts.isEmpty && session.cards.isEmpty)

    let switching = Gate()
    session.configure(StubModel(gate: switching))
    let stale = session.feed!
    let old = Task { await session.receive(snapshot(stale, 1, rows)) }
    await switching.wait()
    session.configure(NumberClaimModel())
    await switching.resume()
    await old.value
    precondition(session.cards.isEmpty && session.model?.mode == .numbers)

    let permission = Gate()
    sink.authorization = permission
    let request = Task { await session.setNotifications(true) }
    await permission.wait()
    await session.setNotifications(false)
    await permission.resume()
    await request.value
    precondition(session.alerts == .off)

    sink.authorization = nil
    let adding = Gate()
    sink.posting = adding
    session.configure(StubModel())
    await session.setNotifications(true)
    let sending = Task { await session.receive(snapshot(session.feed!, 1, rows)) }
    await adding.wait()
    session.configure(nil)
    await adding.resume()
    await sending.value
    precondition(sink.delivered.isEmpty && session.cards.isEmpty)

    sink.posting = nil
    sink.fails = true
    session.configure(StubModel())
    await session.setNotifications(true)
    await session.receive(snapshot(session.feed!, 1, rows))
    precondition(session.alerts == .failed && session.cards.count == 1)
  }

  private static func bridgeBounds() {
    let token = UUID()
    func parse(_ lines: [Row], revision: Any = 1) -> ClaimSnapshot? {
      ClaimSnapshot(arguments: ["feed": token.uuidString, "revision": revision, "lines": lines])
    }
    precondition(parse([row(1, first), row(1, second)]) == nil)
    precondition(parse([], revision: true) == nil && parse([], revision: 1.5) == nil)
    precondition(parse([["key": 1, "ms": 1, "text": first]]) == nil)
    precondition(parse([["key": 1, "ms": 1, "text": first, "final": 1]]) == nil)
    precondition(parse([row(1, "a\u{202e}b"), row(2, String(repeating: "ы", count: 385))])?.lines.isEmpty == true)
    precondition(parse((1...17).map { row($0, first) }) == nil)
  }

  static func main() async throws {
    bridgeBounds()
    verifyEvidence()
    try await referencesAndNoise()
    await optInAndWatch()
    await deduplicationAndRetraction()
    await races()
    print("Claim review synthetic tests passed")
  }
}
