import SwiftUI

// All / History / Snippets tabs below the search field. Tab and Shift-Tab (or
// Control-Tab) switch between them from the keyboard, see `KeyChord`.
struct PopupTabsView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.uiMetrics) private var metrics

  var body: some View {
    HStack(alignment: .center, spacing: metrics.scaled(4)) {
      ForEach(PopupTab.allCases) { tab in
        let isSelected = appState.history.tab == tab
        Button {
          appState.selectTab(tab)
        } label: {
          Text(tab.title)
            .font(metrics.secondaryFont.weight(.medium))
            .padding(.horizontal, metrics.scaled(10))
            .padding(.vertical, metrics.scaled(3))
            .foregroundStyle(isSelected ? Color.white : Color.secondary)
            .background(
              isSelected ? Color.accentColor.opacity(0.85) : Color.secondary.opacity(0.1),
              in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .excludeFromWindowMovableByBackground()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("tab-\(tab.rawValue)")
      }

      Spacer(minLength: metrics.tabsToPreferencesSpacing)

      Text("tab_switch_hint")
        .font(metrics.secondaryFont)
        .foregroundStyle(.tertiary)
        .accessibilityHidden(true)
        .lineLimit(1)
        .padding(.trailing, metrics.tabsToPreferencesSpacing - metrics.scaled(4))

      Button {
        appState.openPreferences()
      } label: {
        Image(systemName: "gearshape")
          .font(.system(size: metrics.toolbarIconSize))
          .frame(width: metrics.toolbarButtonSize, height: metrics.scaled(22))
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      .excludeFromWindowMovableByBackground()
      .help(Text("preferences_tooltip"))
      .accessibilityLabel(Text("preferences"))
      .accessibilityIdentifier("preferences-button")
    }
    .padding(.horizontal, metrics.rowHorizontalPadding + metrics.horizontalPadding / 2)
    .padding(.top, appState.searchVisible ? 0 : metrics.scaled(14))
    .padding(.bottom, metrics.verticalPadding)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Text("tabs_accessibility_label"))
  }
}
