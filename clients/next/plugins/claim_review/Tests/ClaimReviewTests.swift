import Foundation
import UserNotifications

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
    let reader = ClaimWatchReader()
    reader.open(id) { message, deliver in deliver(session.reply(to: message, peer: peer)) }
    precondition(reader.state == .showing(session.cards[0]))
    reader.open(id) { _, deliver in deliver(nil) }
    precondition(reader.state == .unreachable)
    var delayed: ClaimWatchReader.Reply?
    reader.open(id) { _, deliver in delayed = deliver }
    reader.close()
    delayed?(reply)
    precondition(reader.state == .idle)
    reader.open(UUID()) { _, deliver in deliver(reply) }
    precondition(reader.state == .unavailable)
    session.allowWatch(nil)
    precondition(session.reply(to: request, peer: peer).isEmpty)
    reader.open(id) { message, deliver in deliver(session.reply(to: message, peer: peer)) }
    precondition(reader.state == .unavailable)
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
    precondition(session.cards[0].earlier.location == "Пример · § 2")
    precondition(session.cards[0].current.location == "00:10")
    precondition(ClaimQuote(text: dayA, source: .live(milliseconds: 3_661_000)).location == "01:01:01")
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

  private static func bursts() async {
    let sink = Alerts()
    let session = ClaimReviewSession(sink: sink, now: { Date(timeIntervalSince1970: 100) })
    session.configure(NumberClaimModel())
    await session.setNotifications(true)
    let feed = session.feed!
    for revision in 1...100 {
      let update = "The hall seats \(revision + 100) people."
      await session.receive(snapshot(feed, revision, [row(1, first), row(2, update)]))
      precondition(session.cards.count == 1 && session.cards.first?.current.text == update)
    }
    precondition(sink.posts.count == 1 && sink.delivered.isEmpty)
    let rows = (1...16).map { row($0, "The hall seats \($0) people.") }
    await session.receive(snapshot(feed, 101, rows))
    precondition(session.cards.count == 6 && session.cards.first?.currentTerm == "16")
    await session.receive(snapshot(feed, 102, [row(1, first), row(2, first)]))
    precondition(session.cards.isEmpty && sink.posts.count == 1)
    session.configure(nil)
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

  private static func systemRequests() {
    let other = UNNotificationCategory(identifier: "task", actions: [], intentIdentifiers: [], options: [])
    let categories = ClaimNotification.mergeCategories([other])
    precondition(categories.contains(other) && ClaimNotification.mergeCategories(categories).count == 3)
    for language in [ClaimLanguage.en, .ru] {
      let id = UUID()
      let request = ClaimNotification.request(id, language: language)
      let content = request.content
      precondition(content.title == language.title && content.body == language.alert)
      precondition(content.userInfo.count == 1 && content.userInfo[ClaimWire.key] as? String == id.uuidString)
      precondition(request.trigger == nil && request.identifier == ClaimWire.identifier(id))
      let category = categories.first { $0.identifier == content.categoryIdentifier }!
      precondition(category.actions.count == 1 && category.actions[0].title == language.review)
      precondition(category.actions[0].options.contains([.foreground, .authenticationRequired]))
      precondition(ClaimNotification.opened(request, action: ClaimWire.open) == id)
      precondition(ClaimNotification.opened(request, action: UNNotificationDefaultActionIdentifier) == id)
      precondition(ClaimNotification.opened(request, action: UNNotificationDismissActionIdentifier) == nil)
      let unrelated = UNMutableNotificationContent()
      unrelated.categoryIdentifier = "task"
      unrelated.userInfo = content.userInfo
      let task = UNNotificationRequest(identifier: "task", content: unrelated, trigger: nil)
      precondition(ClaimNotification.opened(task, action: UNNotificationDefaultActionIdentifier) == nil)
    }
  }

  static func main() async throws {
    bridgeBounds()
    systemRequests()
    verifyEvidence()
    try await referencesAndNoise()
    await optInAndWatch()
    await deduplicationAndRetraction()
    await bursts()
    await races()
    print("Claim review synthetic tests passed")
  }
}
