import AppKit
import Testing
@testable import Clipboard

@MainActor
struct IgnoredApplicationsTests {
  @Test("Application lists invert their matches in allow-list mode", arguments: [false, true])
  func applicationListMatching(ignoreAllExceptListed: Bool) {
    let ignoredApps = ["com.example.listed"]
    #expect(IgnoredApplications.shouldIgnore(
      bundleIdentifier: "com.example.listed",
      ignoredApps: ignoredApps,
      ignoreAllExceptListed: ignoreAllExceptListed,
      pasteboardTypes: [.png]
    ) == !ignoreAllExceptListed)
    #expect(IgnoredApplications.shouldIgnore(
      bundleIdentifier: "com.example.unlisted",
      ignoredApps: ignoredApps,
      ignoreAllExceptListed: ignoreAllExceptListed,
      pasteboardTypes: [.png]
    ) == ignoreAllExceptListed)
  }

  @Test("Finder screenshots are exempt", arguments: [NSPasteboard.PasteboardType.png, .tiff, .jpeg, .heic])
  func finderScreenshotIsExempt(imageType: NSPasteboard.PasteboardType) {
    #expect(!IgnoredApplications.shouldIgnore(
      bundleIdentifier: finderBundleIdentifier,
      ignoredApps: [finderBundleIdentifier],
      ignoreAllExceptListed: false,
      pasteboardTypes: [imageType]
    ))
    #expect(!IgnoredApplications.shouldIgnore(
      bundleIdentifier: finderBundleIdentifier,
      ignoredApps: [],
      ignoreAllExceptListed: true,
      pasteboardTypes: [imageType, .source]
    ))
  }

  @Test("Finder file and text copies follow the ignore list", arguments: [
    Set<NSPasteboard.PasteboardType>([.png, .fileURL]), [.string], [.png, .string], [.png, .rtf], [.png, .html]
  ])
  func finderFileAndTextCopiesAreIgnored(pasteboardTypes: Set<NSPasteboard.PasteboardType>) {
    #expect(IgnoredApplications.shouldIgnore(
      bundleIdentifier: finderBundleIdentifier,
      ignoredApps: [finderBundleIdentifier],
      ignoreAllExceptListed: false,
      pasteboardTypes: pasteboardTypes
    ))
  }

  @Test("Bundle identifiers preserve valid components and trim surrounding whitespace")
  func normalizesValidBundleIdentifier() {
    #expect(IgnoredApplications.normalizedBundleIdentifier("com.example.My-App_2") == "com.example.My-App_2")
    #expect(IgnoredApplications.normalizedBundleIdentifier(" \tcom.apple.finder\n") == "com.apple.finder")
  }

  @Test("Implausible bundle identifiers are rejected", arguments: [
    "", "\t\n", "single", "com.example.my app", "com.example/myapp", "com..example", ".com", "com.", "com.café"
  ])
  func rejectsInvalidBundleIdentifier(input: String) {
    #expect(IgnoredApplications.normalizedBundleIdentifier(input) == nil)
  }

  @Test("Bundle identifiers can have at most 255 characters")
  func enforcesMaximumLength() {
    let longest = String(repeating: "a", count: 253) + ".b"
    #expect(IgnoredApplications.normalizedBundleIdentifier(longest) == longest)
    #expect(IgnoredApplications.normalizedBundleIdentifier(longest + "c") == nil)
  }
}
