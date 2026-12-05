import Testing

@Suite(.serialized)
enum SharedStateTests {}

import Foundation

extension SharedStateTests {
  // Test instances may be released on a background thread, where their `deinit`
  // still has to reset state isolated to the main actor.
  static func onMainActor(_ body: @MainActor () -> Void) {
    if Thread.isMainThread {
      MainActor.assumeIsolated(body)
    } else {
      DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }
  }
}
