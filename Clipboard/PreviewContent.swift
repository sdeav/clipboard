import Foundation

// How the preview panel should render textual content.
enum PreviewTextStyle: Equatable {
  case prose
  case code

  private static let codeKeywords = [
    "func ", "function ", "def ", "class ", "struct ", "enum ", "import ", "#include",
    "return ", "const ", "let ", "var ", "public ", "private ", "package ", "SELECT ",
    "#!/", "=>", "->", "</", "/>"
  ]

  // Heuristic: multiline text that is indented or full of code punctuation
  // is shown in a monospaced font so that its layout is preserved.
  static func detect(_ text: String) -> PreviewTextStyle {
    // Only a prefix is inspected so that huge clipboard items stay cheap to preview.
    let sample = text.prefix(8_000)
    let lines = sample
      .split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
      .prefix(200)
    guard lines.count >= 2 else { return .prose }

    var score = 0
    var indentedLines = 0
    var punctuatedLines = 0
    for line in lines {
      if line.hasPrefix("  ") || line.hasPrefix("\t") {
        indentedLines += 1
      }
      if let last = line.trimmingCharacters(in: .whitespaces).last, "{};)]:,".contains(last) {
        punctuatedLines += 1
      }
    }

    if indentedLines * 3 >= lines.count {
      score += 1
    }
    if punctuatedLines * 2 >= lines.count {
      score += 1
    }
    if codeKeywords.contains(where: { sample.contains($0) }) {
      score += 1
    }

    return score >= 2 ? .code : .prose
  }
}

// Secondary text displayed beneath an item's title in the list.
enum HistoryItemSubtitle {
  static let separator = " · "

  static func make(
    dimensions: NSSize? = nil,
    application: String?,
    copiedAt: Date,
    now: Date = .now,
    formatter: RelativeDateTimeFormatter = defaultFormatter
  ) -> String {
    var parts: [String] = []
    if let dimensions, dimensions.width > 0, dimensions.height > 0 {
      parts.append("\(Int(dimensions.width))×\(Int(dimensions.height))")
    }
    if let application, !application.isEmpty {
      parts.append(application)
    }
    parts.append(relativeTime(from: copiedAt, to: now, formatter: formatter))
    return parts.joined(separator: separator)
  }

  static func relativeTime(from date: Date, to now: Date, formatter: RelativeDateTimeFormatter) -> String {
    // Avoid "in 0 seconds" for very recent copies and clock skew.
    let interval = min(date.timeIntervalSince(now), -1)
    return formatter.localizedString(fromTimeInterval: interval)
  }

  static let defaultFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    return formatter
  }()
}
