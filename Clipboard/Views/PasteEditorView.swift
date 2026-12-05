import SwiftUI

// Edits the text of a clipboard item or snippet before pasting it. The item itself
// is left unchanged.
struct PasteEditorView: View {
  let item: HistoryItemDecorator
  let onPaste: (String) -> Void

  @Environment(\.dismiss) private var dismiss
  @Environment(\.uiMetrics) private var metrics

  @State private var text: String
  @FocusState private var isFocused: Bool

  private let isCode: Bool

  init(item: HistoryItemDecorator, onPaste: @escaping (String) -> Void) {
    self.item = item
    self.onPaste = onPaste
    let text = AppState.editableText(of: item) ?? ""
    self._text = State(initialValue: text)
    self.isCode = item.snippet?.isCode ?? (PreviewTextStyle.detect(text) == .code)
  }

  private var font: Font {
    isCode
      ? .system(size: metrics.codeFontSize, design: .monospaced)
      : .system(size: metrics.previewFontSize)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: metrics.verticalPadding * 2) {
      Text("paste_editor_title")
        .font(.headline)

      TextEditor(text: $text)
        .font(font)
        .scrollContentBackground(.hidden)
        .padding(metrics.scaled(4))
        .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: metrics.scaled(6)))
        .focused($isFocused)
        .accessibilityLabel(Text("paste_editor_title"))

      HStack {
        Text("paste_editor_hint")
          .font(metrics.secondaryFont)
          .foregroundStyle(.secondary)

        Spacer()

        Button(role: .cancel) {
          dismiss()
        } label: {
          Text("paste_editor_cancel")
        }
        .keyboardShortcut(.cancelAction)

        Button {
          onPaste(text)
        } label: {
          Text("paste_editor_paste")
        }
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(text.isEmpty)
      }
    }
    .padding(metrics.scaled(16))
    .frame(minWidth: metrics.scaled(540), minHeight: metrics.scaled(360))
    .onAppear { isFocused = true }
    .onExitCommand { dismiss() }
  }
}
