import AppIntents

struct Delete: AppIntent, CustomIntentMigratedAppIntent {
  static let intentClassName = "DeleteIntent"

  static let title: LocalizedStringResource = "Delete Item from Clipboard History"
  static let description = IntentDescription("Deletes an item from Clipboard history.")

  @Parameter(title: "Number", default: 1)
  var number: Int

  static var parameterSummary: some ParameterSummary {
    Summary("Delete \(\.$number) Item from Clipboard History")
  }

  private let positionOffset = 1

  func perform() async throws -> some IntentResult {
    try await MainActor.run {
      let index = number - positionOffset
      // Only a page of the history is loaded, the item may be further down.
      AppState.shared.history.ensureLoaded(count: index + 1)
      let items = AppState.shared.history.items
      guard items.indices.contains(index) else {
        throw AppIntentError.notFound
      }

      AppState.shared.history.delete(items[index])
    }

    return .result()
  }
}
