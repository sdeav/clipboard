import SwiftUI

struct SearchFieldView: View {
  var placeholder: LocalizedStringKey
  @Binding var query: String

  @Environment(AppState.self) private var appState
  @Environment(\.uiMetrics) private var metrics

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: metrics.cornerRadius, style: .continuous)
        .fill(Color.secondary)
        .opacity(0.1)
        .frame(height: metrics.searchFieldHeight)

      HStack(spacing: metrics.horizontalPadding) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: metrics.searchIconSize, weight: .regular))
          .frame(width: metrics.searchIconSize, height: metrics.searchIconSize)
          .padding(.leading, metrics.horizontalPadding * 1.5)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)

        TextField(placeholder, text: $query)
          .font(.system(size: metrics.searchFontSize, weight: .light))
          .disableAutocorrection(true)
          .lineLimit(1)
          .textFieldStyle(.plain)
          .onSubmit {
            appState.select(flags: .currentModifierFlags)
          }

        if !query.isEmpty {
          Button {
            query = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: metrics.searchIconSize * 0.75))
              .padding(.trailing, metrics.horizontalPadding * 1.5)
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .accessibilityLabel(Text("search_clear_accessibility_label"))
        }
      }
    }
  }
}

#Preview {
  return List {
    SearchFieldView(placeholder: "search_placeholder", query: .constant(""))
    SearchFieldView(placeholder: "search_placeholder", query: .constant("search"))
  }
  .frame(width: 300)
  .environment(\.locale, .init(identifier: "en"))
}
