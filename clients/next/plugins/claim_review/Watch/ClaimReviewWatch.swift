import SwiftUI
import UserNotifications
import WatchConnectivity

@MainActor
final class ClaimReviewWatch: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
  struct Route: Identifiable { let id: UUID }
  static let shared = ClaimReviewWatch()
  @Published var route: Route?

  static func install() {
    let center = UNUserNotificationCenter.current()
    if center.delegate == nil { center.delegate = shared }
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                           withCompletionHandler completion: @escaping () -> Void) {
    if let id = ClaimNotification.opened(response.notification.request, action: response.actionIdentifier) {
      Task { @MainActor in self.route = Route(id: id) }
    }
    completion()
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                           withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
    let review = ClaimNotification.opened(notification.request, action: UNNotificationDefaultActionIdentifier)
    completion(review == nil ? [] : [.banner])
  }
}

struct ClaimWatchSheet: ViewModifier {
  @ObservedObject private var router = ClaimReviewWatch.shared

  func body(content: Content) -> some View {
    content.sheet(item: $router.route) { item in
      WatchComparison(id: item.id).id(item.id)
    }
  }
}

private struct WatchComparison: View {
  let id: UUID
  @StateObject private var reader = ClaimWatchReader()
  @Environment(\.scenePhase) private var phase
  @Environment(\.locale) private var locale
  private var l: ClaimLanguage { ClaimLanguage(locale.language.languageCode?.identifier) }

  var body: some View {
    Group {
      switch reader.state {
      case .idle, .loading: ProgressView()
      case .showing(let card): ClaimDetail(card: card, language: l)
      case .unavailable:
        ScrollView {
          Text(l.text("Check recent comparisons on iPhone. This review may have expired or watch access is off.",
                      "Откройте сравнения на iPhone. Срок карточки мог истечь или показ на часах отключён."))
        }
      case .unreachable:
        ScrollView {
          Text(l.text("iPhone is unavailable.", "iPhone недоступен."))
          Button(l.text("Try again", "Повторить")) { load() }
        }
      }
    }
    .privacySensitive()
    .opacity(phase == .active ? 1 : 0)
    .onAppear { if phase == .active { load() } }
    .onChange(of: phase) { _, phase in
      if phase == .active { load() } else { reader.close() }
    }
    .onDisappear { reader.close() }
  }

  private func load() {
    guard phase == .active, reader.state != .loading else { return }
    reader.open(id) { message, reply in
      guard WCSession.isSupported() else { return reply(nil) }
      let link = WCSession.default
      guard link.activationState == .activated, link.isReachable else { return reply(nil) }
      link.sendMessage(message, replyHandler: { result in
        DispatchQueue.main.async { reply(result) }
      }, errorHandler: { _ in
        DispatchQueue.main.async { reply(nil) }
      })
    }
  }
}
