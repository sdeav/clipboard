import AppKit

nonisolated enum IgnoredApplications {
  static func shouldIgnore(
    bundleIdentifier: String,
    ignoredApps: [String],
    ignoreAllExceptListed: Bool,
    pasteboardTypes: Set<NSPasteboard.PasteboardType>
  ) -> Bool {
    if bundleIdentifier == finderBundleIdentifier,
       !pasteboardTypes.isDisjoint(with: StorageType.images.types),
       pasteboardTypes.isDisjoint(with: StorageType.files.types + StorageType.text.types) {
      return false
    }

    let isListed = ignoredApps.contains(bundleIdentifier)
    return ignoreAllExceptListed ? !isListed : isListed
  }

  static func normalizedBundleIdentifier(_ input: String) -> String? {
    let identifier = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard identifier.utf8.count <= 255,
          identifier.wholeMatch(of: /[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)+/) != nil else {
      return nil
    }

    return identifier
  }
}
