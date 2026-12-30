import SwiftUI

struct ClaimDetail: View {
  let card: ClaimCard
  let language: ClaimLanguage
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Image(systemName: "text.magnifyingglass").foregroundStyle(accent).accessibilityHidden(true)
          Text(card.mode == .numbers ? language.text("Different numbers", "Разные числа")
                                    : language.text("Check the wording", "Сверьте фразы"))
        }.font(.headline)
        quote(card.current, term: card.currentTerm, heading: language.text("Just said", "Сейчас"))
        Divider()
        quote(card.earlier, term: card.earlierTerm, heading: earlierHeading)
        Divider()
        VStack(alignment: .leading, spacing: 6) {
          Text(card.mode.name(language)).font(.caption).bold()
          Text(card.mode == .numbers
               ? language.text("The wording matches except for the number. Check the context and transcription.",
                               "В остальном фразы совпадают. Проверьте контекст и точность расшифровки.")
               : language.text("The model flagged a possible conflict. Either statement or its transcription may be inaccurate.",
                               "Модель заметила возможное противоречие. В высказываниях или расшифровке возможна ошибка."))
            .font(.footnote).foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, horizontalPadding).padding(.vertical, 10)
    }
    .privacySensitive()
  }

  private var accent: Color {
    scheme == .dark ? Color(red: 0.25, green: 0.85, blue: 0.75) : Color(red: 0, green: 0.39, blue: 0.34)
  }

  private var earlierHeading: String {
    switch card.earlier.source {
    case .live: language.text("Earlier", "Ранее")
    case .reference: language.text("Local source", "Локальный источник")
    }
  }

  private var horizontalPadding: CGFloat {
    #if os(watchOS)
    4
    #else
    16
    #endif
  }

  private func quote(_ quote: ClaimQuote, term: String, heading: String) -> some View {
    var marked = AttributedString(quote.text)
    if let range = marked.range(of: term) {
      marked[range].inlinePresentationIntent = .stronglyEmphasized
      marked[range].underlineStyle = .single
      marked[range].foregroundColor = accent
    }
    return VStack(alignment: .leading, spacing: 4) {
      Text(verbatim: "\(heading) · \(quote.location)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
      Text(marked).font(.body).fixedSize(horizontal: false, vertical: true)
    }
  }
}
