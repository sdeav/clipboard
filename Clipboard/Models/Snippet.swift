import Foundation
import Observation

// Named text kept permanently, independently of the clipboard history and its pins.
// Clearing the history, expiration and the history limit never remove snippets.
@Observable
final class Snippet: Identifiable {
  // Row of the snippet in the storage, or nil until it is stored.
  @ObservationIgnored
  var rowID: Int64?
  var name = ""
  var content = ""
  // Code is previewed and edited in a monospaced font.
  var isCode = false
  var createdAt = Date.now
  var updatedAt = Date.now
  var lastUsedAt: Date?

  init(name: String, content: String, isCode: Bool = false) {
    self.name = name
    self.content = content
    self.isCode = isCode
  }
}
