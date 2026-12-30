import UserNotifications

@MainActor
final class SystemClaimAlerts: ClaimAlerts {
  private let center = UNUserNotificationCenter.current()
  private var adding = Set<UUID>()

  func requestPermission() async -> Bool {
    guard (try? await center.requestAuthorization(options: [.alert])) == true else { return false }
    let categories = await center.notificationCategories()
    center.setNotificationCategories(ClaimNotification.mergeCategories(categories))
    return await allowed()
  }

  private func allowed() async -> Bool {
    let settings = await center.notificationSettings()
    return settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
  }

  func post(id: UUID, language: ClaimLanguage) async throws {
    adding.insert(id)
    defer { adding.remove(id) }
    guard await allowed() else { throw ClaimAlertError.disabled }
    guard adding.contains(id) else { return }
    try await center.add(ClaimNotification.request(id, language: language))
  }

  func remove(_ ids: [UUID]) {
    adding.subtract(ids)
    let identifiers = ids.map(ClaimWire.identifier)
    center.removePendingNotificationRequests(withIdentifiers: identifiers)
    center.removeDeliveredNotifications(withIdentifiers: identifiers)
  }

  private enum ClaimAlertError: Error { case disabled }
}
