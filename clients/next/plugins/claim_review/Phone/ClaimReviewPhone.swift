import SwiftUI
import UIKit
import WatchConnectivity

// A router owned by the optional integration. It never takes the app's
// notification or WatchConnectivity delegate away from its existing owner.
@MainActor
final class ClaimReviewPhone: NSObject, ObservableObject {
  static let shared = ClaimReviewPhone()
  let session = ClaimReviewSession(sink: SystemClaimAlerts())
  @Published var detail: UUID?
  private weak var sheet: UIViewController?
  private var pending: UUID?
  private var binding: Int?
  var sendSubscription: ((Int, String?) -> Void)?

  private override init() {
    super.init()
    session.subscriptionChanged = { [weak self] feed in
      guard let self, let binding = self.binding else { return }
      self.sendSubscription?(binding, feed?.uuidString)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(active), name: UIScene.didActivateNotification,
                                           object: nil)
  }

  func handle(_ method: String, arguments: Any?) -> Bool {
    guard let args = arguments as? [String: Any], let key = args["binding"] as? Int else { return false }
    switch method {
    case "settings":
      if binding != key {
        unbind()
        binding = key
      }
      session.language = ClaimLanguage(args["language"] as? String)
      return show(nil)
    case "snapshot":
      guard binding == key, session.feed != nil, let snapshot = ClaimSnapshot(arguments: args) else { return false }
      Task { await session.receive(snapshot) }
    case "close":
      if binding == key { unbind() }
    default: return false
    }
    return true
  }

  func unbind() {
    binding = nil
    pending = nil
    detail = nil
    session.configure(nil)
    sheet?.dismiss(animated: false)
    sheet = nil
  }

  func open(_ id: UUID) {
    pending = show(id) ? nil : id
  }

  @objc private func active() {
    if let pending { open(pending) }
  }

  private func show(_ id: UUID?) -> Bool {
    if let sheet, sheet.presentingViewController != nil, !sheet.isBeingDismissed {
      detail = id
      return true
    }
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    guard var presenter = scenes.first(where: { $0.activationState == .foregroundActive })?
      .windows.first(where: \.isKeyWindow)?.rootViewController else { return false }
    while let top = presenter.presentedViewController { presenter = top }
    guard !presenter.isBeingDismissed, presenter.viewIfLoaded?.window != nil else { return false }
    detail = id
    let controller = UIHostingController(rootView: ClaimSettings(phone: self, session: session))
    sheet = controller
    presenter.present(controller, animated: true)
    return true
  }

  var currentWatch: URL? {
    guard WCSession.isSupported() else { return nil }
    let link = WCSession.default
    guard link.activationState == .activated, link.isPaired, link.isWatchAppInstalled else { return nil }
    return link.watchDirectoryURL
  }

  nonisolated static func handleWatchMessage(_ message: [String: Any], from link: WCSession,
                                             reply: @escaping ([String: Any]) -> Void) -> Bool {
    guard message[ClaimWire.key] != nil else { return false }
    guard link.activationState == .activated, let peer = link.watchDirectoryURL else {
      reply([:])
      return true
    }
    DispatchQueue.main.async {
      guard peer == shared.currentWatch else { return reply([:]) }
      reply(shared.session.reply(to: message, peer: peer))
    }
    return true
  }
}
