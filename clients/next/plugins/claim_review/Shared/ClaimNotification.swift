import UserNotifications

enum ClaimNotification {
  private static func categoryID(_ language: ClaimLanguage) -> String { ClaimWire.category + "." + language.rawValue }

  static func mergeCategories(_ existing: Set<UNNotificationCategory>) -> Set<UNNotificationCategory> {
    let languages: [ClaimLanguage] = [.en, .ru]
    let owned = languages.map(categoryID)
    var merged = existing.filter { !owned.contains($0.identifier) }
    for language in languages {
      let action = UNNotificationAction(identifier: ClaimWire.open, title: language.review,
                                        options: [.foreground, .authenticationRequired])
      merged.insert(UNNotificationCategory(identifier: categoryID(language), actions: [action],
                                           intentIdentifiers: [], options: []))
    }
    return merged
  }

  static func request(_ id: UUID, language: ClaimLanguage) -> UNNotificationRequest {
    let content = UNMutableNotificationContent()
    content.title = language.title
    content.body = language.alert
    content.categoryIdentifier = categoryID(language)
    content.userInfo = ClaimWire.request(id)
    content.threadIdentifier = ClaimWire.category
    return UNNotificationRequest(identifier: ClaimWire.identifier(id), content: content, trigger: nil)
  }

  static func opened(_ request: UNNotificationRequest, action: String) -> UUID? {
    let content = request.content
    guard action == ClaimWire.open || action == UNNotificationDefaultActionIdentifier,
          [categoryID(.en), categoryID(.ru)].contains(content.categoryIdentifier),
          let key = content.userInfo[ClaimWire.key] as? String else { return nil }
    return UUID(uuidString: key)
  }
}
