import Foundation
import SQLite3

// SQLite's destructor value telling it to copy bound strings and blobs.
private nonisolated let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

nonisolated enum SQLiteValue: Sendable, Equatable {
  case null
  case integer(Int64)
  case real(Double)
  case text(String)
  case blob(Data)

  static func optional(_ value: String?) -> SQLiteValue { value.map { .text($0) } ?? .null }
  static func optional(_ value: Int64?) -> SQLiteValue { value.map { .integer($0) } ?? .null }
  static func optional(_ value: Double?) -> SQLiteValue { value.map { .real($0) } ?? .null }
  static func date(_ value: Date) -> SQLiteValue { .real(value.timeIntervalSinceReferenceDate) }
  static func optional(_ value: Date?) -> SQLiteValue { value.map(date) ?? .null }
  static func bool(_ value: Bool) -> SQLiteValue { .integer(value ? 1 : 0) }
}

nonisolated struct SQLiteError: Error, CustomStringConvertible {
  let code: Int32
  let message: String

  var description: String { "SQLite error \(code): \(message)" }
}

// A connection to a database file. Not thread-safe: every connection is used by one thread
// or actor at a time, e.g. the storage on the main actor and each search on its own.
nonisolated final class SQLiteDatabase: @unchecked Sendable {
  let url: URL
  private let handle: OpaquePointer
  // Prepared statements by SQL, reused instead of being compiled for every query. Statements
  // beyond the limit, e.g. with lists of identifiers of varying length, aren't kept.
  private var statements: [String: SQLiteStatement] = [:]
  private static let statementCacheLimit = 64
  private var transactionDepth = 0

  init(url: URL, readOnly: Bool = false) throws {
    self.url = url
    var handle: OpaquePointer?
    let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOMUTEX
    let result = sqlite3_open_v2(url.path, &handle, flags, nil)
    guard result == SQLITE_OK, let handle else {
      let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open \(url.path)"
      sqlite3_close(handle)
      throw SQLiteError(code: result, message: message)
    }

    self.handle = handle
    sqlite3_busy_timeout(handle, 5_000)
    sqlite3_extended_result_codes(handle, 1)
  }

  deinit {
    statements.values.forEach { $0.finalize() }
    sqlite3_close_v2(handle)
  }

  var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(handle) }
  var changes: Int { Int(sqlite3_changes(handle)) }
  var isInTransaction: Bool { transactionDepth > 0 }

  func execute(_ sql: String) throws {
    var error: UnsafeMutablePointer<CChar>?
    let result = sqlite3_exec(handle, sql, nil, nil, &error)
    guard result == SQLITE_OK else {
      let message = error.map { String(cString: $0) } ?? lastErrorMessage
      sqlite3_free(error)
      throw SQLiteError(code: result, message: message)
    }
  }

  // Runs a statement that returns no rows, e.g. an insert, update or delete.
  func run(_ sql: String, _ values: SQLiteValue...) throws {
    try run(sql, values)
  }

  func run(_ sql: String, _ values: [SQLiteValue]) throws {
    let statement = try prepare(sql)
    defer { release(statement) }
    try statement.bind(values)
    while try statement.step() {}
  }

  // Maps each row of the result. The row is only valid inside `map`.
  func query<T>(_ sql: String, _ values: SQLiteValue..., map: (SQLiteRow) throws -> T) throws -> [T] {
    try query(sql, values, map: map)
  }

  func query<T>(_ sql: String, _ values: [SQLiteValue], map: (SQLiteRow) throws -> T) throws -> [T] {
    var results: [T] = []
    try forEach(sql, values) { results.append(try map($0)) }
    return results
  }

  // Visits the rows one at a time, so that a large result is never held in memory at once.
  func forEach(_ sql: String, _ values: [SQLiteValue] = [], _ body: (SQLiteRow) throws -> Void) throws {
    let statement = try prepare(sql)
    defer { release(statement) }
    try statement.bind(values)
    let row = SQLiteRow(statement: statement.handle)
    while try statement.step() {
      try body(row)
    }
  }

  func scalar(_ sql: String, _ values: SQLiteValue...) throws -> Int64? {
    try scalar(sql, values)
  }

  func scalar(_ sql: String, _ values: [SQLiteValue]) throws -> Int64? {
    try query(sql, values) { $0.isNull(0) ? nil : $0.int64(0) }.first ?? nil
  }

  // Runs `body` in a transaction, or in a savepoint when one is already open, so that its
  // changes are applied together or not at all.
  @discardableResult
  func transaction<T>(_ body: () throws -> T) throws -> T {
    let savepoint = "s\(transactionDepth)"
    try execute(transactionDepth == 0 ? "BEGIN IMMEDIATE" : "SAVEPOINT \(savepoint)")
    transactionDepth += 1
    do {
      let result = try body()
      transactionDepth -= 1
      try execute(transactionDepth == 0 ? "COMMIT" : "RELEASE \(savepoint)")
      return result
    } catch {
      transactionDepth -= 1
      if transactionDepth == 0 {
        try? execute("ROLLBACK")
      } else {
        try? execute("ROLLBACK TO \(savepoint); RELEASE \(savepoint)")
      }
      throw error
    }
  }

  func pragma(_ name: String) -> Int64 {
    (try? scalar("PRAGMA \(name)")) ?? 0
  }

  // Releases the memory of the page cache and of prepared statements not in use.
  func releaseMemory() {
    sqlite3_db_release_memory(handle)
  }

  private var lastErrorMessage: String { String(cString: sqlite3_errmsg(handle)) }

  private func prepare(_ sql: String) throws -> SQLiteStatement {
    if let statement = statements[sql] {
      return statement
    }

    let isCached = statements.count < Self.statementCacheLimit
    var statement: OpaquePointer?
    let flags = isCached ? UInt32(SQLITE_PREPARE_PERSISTENT) : 0
    let result = sqlite3_prepare_v3(handle, sql, -1, flags, &statement, nil)
    guard result == SQLITE_OK, let statement else {
      throw SQLiteError(code: result, message: "\(lastErrorMessage) in \(sql)")
    }

    let prepared = SQLiteStatement(handle: statement, database: self.handle, isCached: isCached)
    if isCached {
      statements[sql] = prepared
    }
    return prepared
  }

  private func release(_ statement: SQLiteStatement) {
    if statement.isCached {
      statement.reset()
    } else {
      statement.finalize()
    }
  }
}

nonisolated final class SQLiteStatement {
  let handle: OpaquePointer
  let isCached: Bool
  private let database: OpaquePointer

  init(handle: OpaquePointer, database: OpaquePointer, isCached: Bool) {
    self.handle = handle
    self.database = database
    self.isCached = isCached
  }

  func bind(_ values: [SQLiteValue]) throws {
    for (offset, value) in values.enumerated() {
      let index = Int32(offset + 1)
      let result: Int32
      switch value {
      case .null:
        result = sqlite3_bind_null(handle, index)
      case .integer(let value):
        result = sqlite3_bind_int64(handle, index, value)
      case .real(let value):
        result = sqlite3_bind_double(handle, index, value)
      case .text(let value):
        result = sqlite3_bind_text(handle, index, value, -1, transient)
      case .blob(let value):
        result = value.withUnsafeBytes { bytes in
          // A zero-length blob, unlike NULL, needs a non-null pointer.
          sqlite3_bind_blob64(handle, index, bytes.baseAddress ?? UnsafeRawPointer(bitPattern: 1), UInt64(bytes.count), transient)
        }
      }
      guard result == SQLITE_OK else {
        throw SQLiteError(code: result, message: String(cString: sqlite3_errmsg(database)))
      }
    }
  }

  // Returns whether a row is available.
  func step() throws -> Bool {
    switch sqlite3_step(handle) {
    case SQLITE_ROW:
      return true
    case SQLITE_DONE:
      return false
    case let result:
      throw SQLiteError(code: result, message: String(cString: sqlite3_errmsg(database)))
    }
  }

  func reset() {
    sqlite3_reset(handle)
    sqlite3_clear_bindings(handle)
  }

  func finalize() {
    sqlite3_finalize(handle)
  }
}

// The current row of a statement.
nonisolated struct SQLiteRow {
  let statement: OpaquePointer

  func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
  func int64(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
  func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }
  func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
  func bool(_ column: Int32) -> Bool { sqlite3_column_int64(statement, column) != 0 }
  func date(_ column: Int32) -> Date { Date(timeIntervalSinceReferenceDate: double(column)) }
  func optionalDate(_ column: Int32) -> Date? { isNull(column) ? nil : date(column) }
  func optionalInt64(_ column: Int32) -> Int64? { isNull(column) ? nil : int64(column) }
  func optionalDouble(_ column: Int32) -> Double? { isNull(column) ? nil : double(column) }

  func string(_ column: Int32) -> String {
    sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
  }

  func optionalString(_ column: Int32) -> String? {
    isNull(column) ? nil : string(column)
  }

  func data(_ column: Int32) -> Data? {
    guard !isNull(column) else { return nil }

    let count = Int(sqlite3_column_bytes(statement, column))
    guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return Data() }

    return Data(bytes: bytes, count: count)
  }

  // Number of bytes of a blob or text without copying it.
  func byteCount(_ column: Int32) -> Int { Int(sqlite3_column_bytes(statement, column)) }

  // The blob without copying it, valid only until the row changes.
  func withUnsafeBlob<T>(_ column: Int32, _ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
    let count = Int(sqlite3_column_bytes(statement, column))
    return try body(UnsafeRawBufferPointer(start: sqlite3_column_blob(statement, column), count: count))
  }
}
