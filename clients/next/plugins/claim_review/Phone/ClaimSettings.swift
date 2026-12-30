import SwiftUI

struct ClaimSettings: View {
  @ObservedObject var phone: ClaimReviewPhone
  @ObservedObject var session: ClaimReviewSession
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @State private var missingWatch = false

  private var l: ClaimLanguage { session.language }

  var body: some View {
    NavigationView {
      Group {
        if let id = phone.detail {
          if let card = session.card(id) {
            ClaimDetail(card: card, language: l)
          } else {
            Text(l.expired).padding()
          }
        } else {
          Form {
            modelSection
            notificationSection
            if session.feed != nil { history }
          }
        }
      }
      .navigationTitle(phone.detail == nil ? l.title : l.review)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .navigationBarLeading) {
          if phone.detail != nil && session.feed != nil {
            Button { phone.detail = nil } label: {
              Image(systemName: "chevron.backward").accessibilityLabel(Text(l.title))
            }
          }
        }
        ToolbarItem(placement: .confirmationAction) { Button(l.text("Done", "Готово")) { dismiss() } }
      }
      .opacity(scenePhase == .active ? 1 : 0)
    }
    .navigationViewStyle(.stack).tint(.teal)
  }

  private var modelSection: some View {
    Section {
      option(nil, name: l.text("Off", "Выключено"))
      option(.numbers, name: ClaimMode.numbers.name(l))
      option(.apple, name: ClaimMode.apple.name(l)).disabled(!AppleClaimModel.available)
      if !AppleClaimModel.available || session.issue == .unavailable {
        Text(l.text("The Apple model needs iOS 26 or later and Apple Intelligence ready on this iPhone.",
                    "Для модели Apple нужны iOS 26 или новее и доступная на iPhone Apple Intelligence."))
          .font(.footnote).foregroundStyle(.secondary)
      }
      if session.issue == .unsupportedLanguage {
        Text(l.text("The model doesn’t support this speech language.", "Модель не поддерживает язык речи."))
          .font(.footnote).foregroundStyle(.secondary)
      }
    } header: {
      Text(l.text("Model for this session", "Модель на этот сеанс"))
    } footer: {
      Text(l.text("Choose a model to compare new Live statements on this iPhone. Switching clears reviews and alerts.",
                  "Выберите модель для сравнения новых фраз на iPhone. Смена модели очищает карточки и выключает уведомления."))
    }
  }

  private func option(_ mode: ClaimMode?, name: String) -> some View {
    let selected = session.model?.mode == mode
    return Button {
      guard !selected else { return }
      missingWatch = false
      switch mode {
      case .none: session.configure(nil)
      case .numbers: session.configure(NumberClaimModel())
      case .apple: if AppleClaimModel.available { session.configure(AppleClaimModel()) }
      }
    } label: {
      HStack(spacing: 12) {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
        Text(name).multilineTextAlignment(.leading).foregroundStyle(.primary)
      }.frame(minHeight: 44)
    }
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private var notificationSection: some View {
    Section {
      Toggle(l.text("Notifications", "Уведомления"), isOn: Binding(
        get: { session.alerts == .allowed },
        set: { on in
          missingWatch = false
          Task { await session.setNotifications(on) }
        }
      )).disabled(session.feed == nil || session.alerts == .requesting)
      if session.alerts == .denied || session.alerts == .failed {
        Text(l.text("Alerts are unavailable. Check notification settings for Omi Next and try again.",
                    "Уведомления недоступны. Проверьте разрешения Omi Next и повторите попытку."))
          .font(.footnote).foregroundStyle(.secondary)
      }
      Toggle(l.text("Show quotes on Apple Watch", "Показывать цитаты на Apple Watch"), isOn: Binding(
        get: { session.watchEnabled },
        set: { on in
          session.allowWatch(on ? phone.currentWatch : nil)
          missingWatch = on && !session.watchEnabled
        }
      )).disabled(session.alerts != .allowed)
      if missingWatch {
        Text(l.text("Connect a watch with Omi Next and try again.",
                    "Подключите часы с Omi Next и повторите попытку.")).font(.footnote)
      }
    } footer: {
      Text(l.text("One alert appears on iPhone or Apple Watch, without quotes. If allowed, this watch requests both quotes when you open a new alert.",
                  "Уведомление придёт на iPhone или часы без текста беседы. С вашего разрешения при открытии уведомления часы запросят обе цитаты."))
    }
  }

  private var history: some View {
    Section {
      if session.cards.isEmpty {
        Text(l.text("No differences to show yet. Each comparison needs two quotes.",
                    "Пока нет расхождений для показа. Для сравнения нужны две цитаты."))
          .font(.subheadline).foregroundStyle(.secondary)
      }
      ForEach(session.cards) { card in
        Button { phone.detail = card.id } label: {
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: card.current.location).font(.caption).monospacedDigit()
              Text(verbatim: card.current.text).lineLimit(2).foregroundStyle(.primary)
            }.multilineTextAlignment(.leading)
            Spacer()
            Image(systemName: "chevron.forward").accessibilityHidden(true)
          }.privacySensitive()
        }
      }
    } header: {
      Text(l.text("Recent comparisons", "Недавние сравнения"))
    } footer: {
      Text(l.text("Cards last up to 10 minutes and disappear when the source text changes or leaves Live.",
                  "Карточки доступны до 10 минут. Они исчезают, если фраза изменилась или вышла из окна сравнения."))
    }
  }
}
