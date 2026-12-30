import Combine
import Foundation

@MainActor
protocol ClaimAlerts {
  func requestPermission() async -> Bool
  func post(id: UUID, language: ClaimLanguage) async throws
  func remove(_ ids: [UUID])
}

@MainActor
final class ClaimReviewSession: ObservableObject {
  enum AlertState { case off, requesting, allowed, denied, failed }

  @Published private(set) var feed: UUID?
  @Published private(set) var model: (any ClaimModel)?
  @Published private(set) var issue: ClaimModelError?
  @Published private(set) var cards = [ClaimCard]()
  @Published private(set) var alerts = AlertState.off
  @Published private(set) var watchEnabled = false
  @Published var language = ClaimLanguage.en

  // A new token invalidates the previous Dart subscription, including events
  // already queued across the platform channel. No preferences or text on disk.
  var subscriptionChanged: ((UUID?) -> Void)?
  let references: [ClaimQuote]
  private let sink: any ClaimAlerts
  private let now: () -> Date
  private var revision = 0
  private var window = [ClaimLine]()
  private var pending = [(line: ClaimLine, notification: UUID?)]()
  private var operation: Task<ClaimMatch?, Error>?
  private var expiry: Task<Void, Never>?
  private var expiryDates = [UUID: Date]()
  private var recent = [[Int]: Date]()
  private var lastAlert: Date?
  private var alertEpoch = UUID()
  private var sent = Set<UUID>()
  private var shared = Set<UUID>()
  private var watch: URL?
  private static let lifetime: TimeInterval = 600

  init(sink: any ClaimAlerts, references: [ClaimQuote] = [], now: @escaping () -> Date = Date.init) {
    self.sink = sink
    self.now = now
    self.references = Array(references.filter {
      if case .reference = $0.source { return $0.valid && ClaimEvidence.eligible($0.text) }
      return false
    }.prefix(4))
  }

  func configure(_ selected: (any ClaimModel)?) {
    operation?.cancel()
    operation = nil
    expiry?.cancel()
    resetAlerts()
    revision = 0
    window = []
    pending = []
    cards = []
    expiryDates = [:]
    recent = [:]
    lastAlert = nil
    issue = nil
    model = selected
    feed = selected == nil ? nil : UUID()
    subscriptionChanged?(feed)
  }

  func setNotifications(_ enabled: Bool) async {
    guard enabled, feed != nil else { resetAlerts(); return }
    guard alerts != .requesting, alerts != .allowed else { return }
    let epoch = alertEpoch
    alerts = .requesting
    let granted = await sink.requestPermission()
    guard alertEpoch == epoch else { return }
    alerts = granted ? .allowed : .denied
  }

  private func resetAlerts(_ state: AlertState = .off) {
    alertEpoch = UUID()
    if !sent.isEmpty { sink.remove(Array(sent)) }
    sent = []
    alerts = state
    allowWatch(nil)
  }

  // watchDirectoryURL is a transient pairing discriminator. It is never
  // transmitted, logged, or stored. Enabling sharing is not retroactive.
  func allowWatch(_ peer: URL?) {
    shared = []
    watch = alerts == .allowed ? peer : nil
    watchEnabled = watch != nil
  }

  func reply(to message: [String: Any], peer: URL?) -> [String: Any] {
    guard let id = ClaimWire.requestedID(message), let peer, peer == watch, shared.contains(id),
          alerts == .allowed, let card = card(id) else { return [:] }
    return ClaimWire.encode(card)
  }

  func card(_ id: UUID) -> ClaimCard? {
    guard let end = expiryDates[id], end > now() else { return nil }
    return cards.first { $0.id == id }
  }

  // Snapshots replace each other even while the model is busy. There is one
  // worker per opt-in and at most one current window of work, never a backlog.
  func receive(_ snapshot: ClaimSnapshot) async {
    guard let model, let feed, snapshot.feed == feed, snapshot.revision > revision else { return }
    revision = snapshot.revision
    let previous = Set(window)
    window = snapshot.lines
    let live = Set(window)
    pending.removeAll { !live.contains($0.line) }
    for line in window where !previous.contains(line) && ClaimEvidence.eligible(line.quote.text) {
      pending.append((line, alerts == .allowed ? alertEpoch : nil))
    }
    prune()
    guard operation == nil else { return }

    while self.feed == feed, !pending.isEmpty {
      let (line, notification) = pending.removeFirst()
      guard let position = window.firstIndex(of: line) else { continue }
      let sources = window[..<position].reversed().map(\.quote).filter { ClaimEvidence.eligible($0.text) }
      let context = Array(sources.prefix(6)) + references
      guard !context.isEmpty else { continue }

      let task = Task {
        try Task.checkCancellation()
        return try await model.compare(line.quote.text, with: context.map(\.text))
      }
      operation = task
      defer { if self.feed == feed { operation = nil } }
      let deadline = Task {
        try await Task.sleep(nanoseconds: 8_000_000_000)
        task.cancel()
      }
      let result = await task.result
      deadline.cancel()
      guard self.feed == feed else { return }
      guard window.contains(line) else { continue }
      guard !task.isCancelled, case .success(let match) = result else {
        if case .failure(let error as ClaimModelError) = result { issue = error }
        else { issue = .unavailable }
        continue
      }
      issue = nil
      guard let match, let card = ClaimEvidence.card(match, mode: model.mode, current: line.quote, sources: context),
            stillPresent(card.earlier), remember(card) else { continue }
      if let notification, notification == alertEpoch { await notify(card.id, epoch: notification) }
    }
  }

  private func stillPresent(_ quote: ClaimQuote) -> Bool {
    references.contains(quote) || window.contains { $0.quote == quote }
  }

  private func remember(_ card: ClaimCard) -> Bool {
    let time = now()
    // Process-local keys avoid retaining withdrawn text in the repeat filter.
    let pair = [card.earlier.text, card.current.text].map { text in
      if let slot = NumberClaimModel.NumberSlot(text) { return "\(slot.frame) \(slot.value)".hashValue }
      return ClaimEvidence.normalized(text).hashValue
    }.sorted()
    if let date = recent[pair], date > time { return false }
    let end = time.addingTimeInterval(Self.lifetime)
    recent[pair] = end
    if recent.count > 64, let oldest = recent.min(by: { $0.value < $1.value }) { recent[oldest.key] = nil }
    expiryDates[card.id] = end
    cards.insert(card, at: 0)
    prune()
    return true
  }

  private func notify(_ id: UUID, epoch: UUID) async {
    let time = now()
    if let lastAlert, time.timeIntervalSince(lastAlert) < 30 { return }
    lastAlert = time
    sent.insert(id)
    if watchEnabled { shared.insert(id) }
    do {
      try await sink.post(id: id, language: language)
      // add() may finish after a correction, opt-out or owner change.
      if epoch != alertEpoch || !sent.contains(id) { sink.remove([id]) }
    } catch {
      if epoch == alertEpoch { resetAlerts(.failed) }
    }
  }

  private func prune() {
    let time = now()
    recent = recent.filter { $0.value > time }
    let kept = cards.filter { card in
      (expiryDates[card.id] ?? .distantPast) > time && stillPresent(card.current) && stillPresent(card.earlier)
    }.prefix(6)
    if kept.count != cards.count {
      cards = Array(kept)
      let ids = Set(cards.map(\.id))
      expiryDates = expiryDates.filter { ids.contains($0.key) }
      let removed = sent.subtracting(ids)
      if !removed.isEmpty { sink.remove(Array(removed)) }
      sent.formIntersection(ids)
      shared.formIntersection(ids)
    }
    expiry?.cancel()
    if let end = expiryDates.values.min() {
      let seconds = min(Self.lifetime, max(0.1, end.timeIntervalSince(time)))
      expiry = Task { [weak self] in
        do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
        self?.prune()
      }
    }
  }
}
