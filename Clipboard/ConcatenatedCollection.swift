/// A random-access view over several arrays that does not allocate combined storage.
nonisolated struct ConcatenatedCollection<Element>: RandomAccessCollection {
  typealias Index = Int

  private let parts: [[Element]]

  init(_ parts: [Element]...) {
    self.parts = parts
  }

  var startIndex: Int { 0 }
  var endIndex: Int { parts.reduce(0) { $0 + $1.count } }

  subscript(position: Int) -> Element {
    precondition(position >= startIndex && position < endIndex, "Index out of bounds")
    var position = position
    for part in parts {
      if position < part.count {
        return part[position]
      }
      position -= part.count
    }
    preconditionFailure("Index out of bounds")
  }

  func index(after index: Int) -> Int {
    index + 1
  }

  func index(before index: Int) -> Int {
    index - 1
  }

  func index(_ index: Int, offsetBy distance: Int) -> Int {
    index + distance
  }

  func distance(from start: Int, to end: Int) -> Int {
    end - start
  }

  func toArray() -> [Element] {
    parts.flatMap { $0 }
  }
}

extension ConcatenatedCollection: Equatable where Element: Equatable {}
