import SwiftUI

struct SnippetEditorView: View {
  @Environment(\.dismiss) private var dismiss
  // Follows the popup's UI scale; unscaled in Preferences.
  @Environment(\.uiMetrics) private var metrics

  @State private var draft: Snippets.Draft
  @FocusState private var isNameFocused: Bool

  private let snippet: Snippet?
  private let originalDraft: Snippets.Draft?
  private let onSave: (Snippet) -> Void

  init(snippet: Snippet?, draft: Snippets.Draft, onSave: @escaping (Snippet) -> Void = { _ in }) {
    let originalDraft = snippet.map { Snippets.Draft(name: $0.name, content: $0.content, isCode: $0.isCode) }
    self.snippet = snippet
    self.originalDraft = originalDraft?.validated
    self.onSave = onSave
    self._draft = State(initialValue: originalDraft ?? draft)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(title)
        .font(.headline)
        .accessibilityAddTraits(.isHeader)

      HStack {
        Text("snippets_name")
        TextField("", text: $draft.name)
          .accessibilityLabel(Text("snippets_name"))
          .focused($isNameFocused)
      }

      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("snippets_content")
            .font(.headline)
          Spacer()
          Toggle("snippets_code", isOn: $draft.isCode)
        }

        TextEditor(text: $draft.content)
          .font(
            draft.isCode
              ? .system(size: metrics.codeFontSize, design: .monospaced)
              : .system(size: metrics.previewFontSize)
          )
          .accessibilityLabel(Text("snippets_content"))
          .overlay {
            RoundedRectangle(cornerRadius: 5)
              .strokeBorder(.quaternary)
              .allowsHitTesting(false)
          }
      }

      HStack {
        Spacer()
        Button("snippets_cancel", role: .cancel) {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button("snippets_save", action: save)
          .keyboardShortcut(.return, modifiers: .command)
          .disabled(draftToSave == nil)
      }
    }
    .padding(16)
    .frame(minWidth: 540, minHeight: 380)
    .onAppear { isNameFocused = true }
    .onExitCommand { dismiss() }
  }

  private var title: LocalizedStringKey {
    snippet == nil ? "snippets_editor_new_title" : "snippets_editor_edit_title"
  }

  private var draftToSave: Snippets.Draft? {
    guard let validated = draft.validated, validated != originalDraft else { return nil }

    return validated
  }

  private func save() {
    guard let draftToSave else { return }

    let savedSnippet: Snippet
    if let snippet {
      guard Snippets.shared.update(snippet, with: draftToSave) else { return }

      savedSnippet = snippet
    } else {
      guard let snippet = Snippets.shared.create(draftToSave) else { return }

      savedSnippet = snippet
    }

    onSave(savedSnippet)
    dismiss()
  }
}
