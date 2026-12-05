import Defaults
import SwiftUI

enum SelectionAppearance {
  case none
  case topConnection
  case bottomConnection
  case topBottomConnection

  func rect(cornerRadius: CGFloat) -> some Shape {
    var cornerRadii = RectangleCornerRadii()
    switch self {
    case .none:
      cornerRadii.topLeading = cornerRadius
      cornerRadii.topTrailing = cornerRadius
      cornerRadii.bottomLeading = cornerRadius
      cornerRadii.bottomTrailing = cornerRadius
    case .topConnection:
      cornerRadii.bottomLeading = cornerRadius
      cornerRadii.bottomTrailing = cornerRadius
    case .bottomConnection:
      cornerRadii.topLeading = cornerRadius
      cornerRadii.topTrailing = cornerRadius
    case .topBottomConnection:
      break
    }
    return .rect(cornerRadii: cornerRadii)
  }
}

struct ListItemView<Title: View, ID: Hashable>: View {
  var id: ID
  var selectionId: UUID
  var appIcon: ApplicationImage?
  var image: NSImage?
  var accessoryImage: NSImage?
  // SF Symbol in front of the title, e.g. to mark snippets.
  var symbolName: String?
  var attributedTitle: AttributedString?
  // Secondary line shown beneath the title, e.g. source application and copy time.
  var subtitle: String?
  var shortcuts: [KeyShortcut]
  var isSelected: Bool
  var selectionIndex: Int?
  var help: LocalizedStringKey?
  var selectionAppearance: SelectionAppearance = .none
  // Complete description used when the row's visual content is hidden from accessibility.
  var accessibilityLabel: String = ""
  @ViewBuilder var title: () -> Title

  @Default(.showApplicationIcons) private var showIcons
  @Environment(AppState.self) private var appState
  @Environment(ModifierFlags.self) private var modifierFlags
  @Environment(\.uiMetrics) private var metrics

  // Use the same selection number for the visible badge and accessibility value.
  private var displaySelectionIndex: String? {
    selectionIndex.map { "\($0 + 1)" }
  }

  @ViewBuilder
  private var subtitleView: some View {
    if let subtitle, !subtitle.isEmpty {
      Text(verbatim: subtitle)
        .font(metrics.secondaryFont)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
        .accessibilityHidden(true)
    }
  }

  var body: some View {
    HStack(spacing: 0) {
      if showIcons, let appIcon {
        AppImageView(appImage: appIcon, size: NSSize(width: metrics.iconSize, height: metrics.iconSize))
          .padding(.leading, metrics.rowHorizontalPadding / 2)
          .padding(.vertical, metrics.verticalPadding / 2)
      }

      Spacer()
        .frame(width: showIcons && appIcon != nil ? metrics.rowSpacing : metrics.rowHorizontalPadding)

      if let symbolName {
        Image(systemName: symbolName)
          .font(metrics.titleFont)
          .foregroundStyle(isSelected ? Color.white : Color.accentColor)
          .frame(width: metrics.iconSize)
          .accessibilityHidden(true)
          .padding(.trailing, metrics.rowSpacing / 2)
      }

      if let accessoryImage {
        Image(nsImage: accessoryImage)
          .accessibilityIdentifier("copy-history-item")
          .accessibilityHidden(true)
          .padding(.trailing, metrics.rowSpacing / 2)
          .padding(.vertical, metrics.verticalPadding / 2)
      }

      // Images show their thumbnail next to the title and subtitle, like any other row.
      if let image {
        Image(nsImage: image)
          .accessibilityIdentifier("copy-history-item")
          .accessibilityHidden(true)
          .padding(.trailing, metrics.rowSpacing)
          .padding(.vertical, metrics.verticalPadding / 2)
      }

      VStack(alignment: .leading, spacing: metrics.scaled(2)) {
        ListItemTitleView(attributedTitle: attributedTitle, title: title)
          .font(metrics.titleFont)
          .accessibilityHidden(true)
        subtitleView
      }
      .padding(.trailing, metrics.rowSpacing / 2)

      Spacer()

      HStack(spacing: metrics.rowSpacing / 2) {
        if let displaySelectionIndex {
          Text(displaySelectionIndex)
            .font(metrics.secondaryFont)
            .frame(minWidth: metrics.scaled(12), alignment: .center)
            .padding(metrics.scaled(3))
            .background(
              Color.secondary.opacity(isSelected ? 0.5 : 0.8),
              in: Capsule()
            )
            .foregroundStyle(Color.white)
            .accessibilityHidden(true)
        }

        if !shortcuts.isEmpty {
          ZStack(alignment: .trailing) {
            ForEach(shortcuts) { shortcut in
              let visible = shortcut.isVisible(shortcuts, modifierFlags.flags)
              KeyboardShortcutView(shortcut: shortcut)
                .font(metrics.secondaryFont)
                .opacity(visible ? 1 : 0)
                .accessibilityHidden(true)
                .frame(width: visible ? nil : 0)
            }
          }
        }
      }
      .padding(.trailing, metrics.rowHorizontalPadding)
    }
    .frame(minHeight: metrics.rowHeight)
    .id(id)
    .frame(maxWidth: .infinity, alignment: .leading)
    .foregroundStyle(isSelected ? Color.white : .primary)
    // macOS 26 broke hovering if no background is present.
    // The slight opcaity white background is a workaround
    .background(
      isSelected ? Color.accentColor.opacity(0.8) : .white.opacity(0.001),
      in: selectionAppearance.rect(cornerRadius: metrics.cornerRadius)
    )
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(accessibilityLabel))
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .accessibilityValue(Text(displaySelectionIndex ?? ""))
    .hoverSelectionId(selectionId)
    .help(help ?? "")
  }
}
