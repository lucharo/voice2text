import CSQLite
import Foundation

public struct DatabaseError: Error, Equatable, CustomStringConvertible {
  public let code: Int32
  public let description: String
}

/// One open SQLite database, closed when let go of.
final class Database {
  private let handle: OpaquePointer

  init(_ file: URL, toRead: Bool = false) throws {
    var handle: OpaquePointer?
    let code = sqlite3_open_v2(file.path, &handle, toRead ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
    guard code == SQLITE_OK, let handle else {
      sqlite3_close(handle)
      throw DatabaseError(code: code, description: "cannot open \(file.lastPathComponent)")
    }
    self.handle = handle
    sqlite3_busy_timeout(handle, 5000)  // as Python waits for another writer
  }

  deinit { sqlite3_close(handle) }

  /// Runs one statement and returns its rows, each a value for every column that is not empty.
  @discardableResult
  func run(_ sql: String, _ values: [JSONValue] = []) throws -> [[String: JSONValue]] {
    var statement: OpaquePointer?
    try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
    defer { sqlite3_finalize(statement) }
    for (value, index) in zip(values, Int32(1)...) { try check(bind(value, to: index, of: statement)) }
    var rows: [[String: JSONValue]] = []
    while true {
      let code = sqlite3_step(statement)
      if code == SQLITE_DONE { return rows }
      guard code == SQLITE_ROW else { throw error(code) }
      var row: [String: JSONValue] = [:]
      for column in 0..<sqlite3_column_count(statement) {
        row[String(cString: sqlite3_column_name(statement, column))] = value(at: column, of: statement)
      }
      rows.append(row)
    }
  }

  /// All that `body` writes, or none of it. Another writer waits, and has finished before `body` begins.
  func transaction<T>(_ body: () throws -> T) throws -> T {
    try run("BEGIN IMMEDIATE")
    do {
      let result = try body()
      try run("COMMIT")
      return result
    } catch {
      _ = try? run("ROLLBACK")
      throw error
    }
  }

  var lastRow: Int64 { sqlite3_last_insert_rowid(handle) }

  private func bind(_ value: JSONValue, to index: Int32, of statement: OpaquePointer?) throws -> Int32 {
    switch value {
    case .null: return sqlite3_bind_null(statement, index)
    case .bool(let bool): return sqlite3_bind_int64(statement, index, bool ? 1 : 0)
    case .int(let int): return sqlite3_bind_int64(statement, index, int)
    case .real(let real): return sqlite3_bind_double(statement, index, real)
    case .text(let text):
      let copied = unsafeBitCast(-1, to: sqlite3_destructor_type.self)  // SQLITE_TRANSIENT
      return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), copied)
    case .list, .object: return try bind(.text(value.json()), to: index, of: statement)
    }
  }

  private func value(at column: Int32, of statement: OpaquePointer?) -> JSONValue? {
    switch sqlite3_column_type(statement, column) {
    case SQLITE_NULL: return nil
    case SQLITE_INTEGER: return .int(sqlite3_column_int64(statement, column))
    case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
    default:
      guard let bytes = sqlite3_column_text(statement, column) else { return nil }
      let count = Int(sqlite3_column_bytes(statement, column))
      return .text(String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self))
    }
  }

  private func check(_ code: Int32) throws { if code != SQLITE_OK { throw error(code) } }

  private func error(_ code: Int32) -> DatabaseError {
    DatabaseError(code: code, description: String(cString: sqlite3_errmsg(handle)))
  }
}

extension JSONValue {
  /// On one line, an object's fields in alphabetical order.
  public func json() throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(self), as: UTF8.self)
  }

  /// Nil when `text` is not JSON. Takes the NaN that Python writes for a number it could not work out.
  package init?(json text: String) {
    let decoder = JSONDecoder()
    decoder.allowsJSON5 = true
    guard let value = try? decoder.decode(JSONValue.self, from: Data(text.utf8)) else { return nil }
    self = value
  }
}
