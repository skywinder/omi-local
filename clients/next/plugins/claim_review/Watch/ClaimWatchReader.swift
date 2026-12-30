import Combine
import Foundation

// Only the currently visible action can consume its reply. The watch never
// saves quotes or queues transfers for later delivery.
@MainActor
final class ClaimWatchReader: ObservableObject {
  enum State: Equatable { case idle, loading, unreachable, unavailable, showing(ClaimCard) }
  typealias Reply = @MainActor ([String: Any]?) -> Void

  @Published private(set) var state = State.idle
  private var ticket: UUID?
  private var timeout: Task<Void, Never>?

  func open(_ id: UUID, send: ([String: Any], @escaping Reply) -> Void) {
    let request = UUID()
    ticket = request
    state = .loading
    expire(after: 8, as: .unreachable)
    send(ClaimWire.request(id)) { [weak self] message in
      guard let self, self.ticket == request else { return }
      self.ticket = nil
      self.timeout?.cancel()
      guard let message else { self.state = .unreachable; return }
      guard let card = ClaimWire.decode(message, expected: id) else { self.state = .unavailable; return }
      self.state = .showing(card)
      self.expire(after: 60, as: .unavailable)
    }
  }

  func close() {
    ticket = nil
    timeout?.cancel()
    state = .idle
  }

  private func expire(after seconds: UInt64, as state: State) {
    timeout?.cancel()
    timeout = Task { [weak self] in
      do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
      self?.ticket = nil
      self?.state = state
    }
  }
}
