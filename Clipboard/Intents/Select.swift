import AppIntents

struct Select: AppIntent, CustomIntentMigratedAppIntent {
  static let intentClassName = "SelectIntent"

  static let title: LocalizedStringResource = "Select Item in Clipboard History"
  static let description = IntentDescription("""
  Selects an item in Clipboard history.
  Depending on Clipboard settings, it might trigger pasting of the selected item.
  """)

  static var parameterSummary: some ParameterSummary {
    Summary("Select \(\.$number) Item in Clipboard History")
  }

  @Parameter(title: "Number", default: 1, requestValueDialog: "What is the number of the item?")
  var number: Int

  private let positionOffset = 1

  func perform() async throws -> some IntentResult & ReturnsValue<String> {
    let value = try await MainActor.run { () -> String in
      let index = number - positionOffset
      // Only a page of the history is loaded, the item may be further down.
      AppState.shared.history.ensureLoaded(count: index + 1)
      let items = AppState.shared.history.items
      guard items.indices.contains(index) else {
        throw AppIntentError.notFound
      }

      let value = items[index].title
      AppState.shared.history.select(items[index], flags: .currentModifierFlags)

      return value
    }

    return .result(value: value)
  }
}
