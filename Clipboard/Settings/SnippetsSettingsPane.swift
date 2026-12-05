import SwiftUI
import Settings

struct SnippetsSettingsPane: View {
  @State private var query = ""
  @State private var selection: Set<ObjectIdentifier> = []
  @State private var editor: Editor?
  @State private var pendingDeletion: [Snippet]?

  private struct Editor: Identifiable {
    let id = UUID()
    let snippet: Snippet?
  }

  var body: some View {
    let all = Snippets.shared.all
    let snippets = Snippets.search(query, in: all, mode: .exact).map(\.snippet)
    let selectedSnippets = snippets.filter { selection.contains(ObjectIdentifier($0)) }
    let emptyMessage: LocalizedStringKey = all.isEmpty ? "snippets_empty" : "snippets_no_matches"

    Settings.Container(contentWidth: 650) {
      Settings.Section(title: "") {
        VStack(alignment: .leading, spacing: 8) {
          TextField("snippets_search_placeholder", text: $query)

          List(selection: $selection) {
            ForEach(snippets) { snippet in
              row(for: snippet)
                .tag(ObjectIdentifier(snippet))
            }
          }
          .frame(height: 250)
          .overlay {
            if snippets.isEmpty {
              Text(emptyMessage)
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
            }
          }
          .onDeleteCommand { confirmDeletion(of: selectedSnippets) }

          HStack {
            ControlGroup {
              Button("snippets_add", systemImage: "plus") {
                editor = Editor(snippet: nil)
              }
              .help(Text("snippets_add"))

              Button("snippets_remove", systemImage: "minus") {
                confirmDeletion(of: selectedSnippets)
              }
              .help(Text("snippets_remove"))
              .disabled(selectedSnippets.isEmpty)
            }
            .labelStyle(.iconOnly)

            Spacer()

            Button("snippets_edit") {
              if let snippet = selectedSnippets.first {
                editor = Editor(snippet: snippet)
              }
            }
            .disabled(selectedSnippets.count != 1)
          }

          Text("snippets_description")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .onAppear { Snippets.shared.load() }
    .sheet(item: $editor) { editor in
      SnippetEditorView(snippet: editor.snippet, draft: Snippets.Draft())
    }
    .confirmationDialog(
      deletionTitle,
      isPresented: Binding(
        get: { pendingDeletion != nil },
        set: { if !$0 { pendingDeletion = nil } }
      ),
      titleVisibility: .visible,
      presenting: pendingDeletion
    ) { snippets in
      Button("snippets_delete", role: .destructive) {
        Snippets.shared.delete(snippets)
        selection.removeAll()
      }
      Button("snippets_cancel", role: .cancel) {}
    } message: { _ in
      Text("snippets_delete_confirmation_message")
    }
  }

  private var deletionTitle: Text {
    let count = pendingDeletion?.count ?? 0
    let key = count == 1 ? "snippets_delete_confirmation_title_single" : "snippets_delete_confirmation_title"
    return Text(String(format: NSLocalizedString(key, comment: ""), count))
  }

  private func row(for snippet: Snippet) -> some View {
    HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(snippet.name)
          .bold()
          .lineLimit(1)
        Text(snippet.content.trimmingCharacters(in: .whitespacesAndNewlines))
          .font(.callout)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 0)

      if snippet.isCode {
        Text("snippets_code")
          .font(.caption)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(.quaternary, in: Capsule())
      }
    }
    .padding(.vertical, 3)
    .contentShape(Rectangle())
    .simultaneousGesture(TapGesture(count: 2).onEnded {
      editor = Editor(snippet: snippet)
    })
  }

  private func confirmDeletion(of snippets: [Snippet]) {
    guard !snippets.isEmpty else { return }

    pendingDeletion = snippets
  }
}
