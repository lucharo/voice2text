import Foundation

/// Every dictation and transcribed file, one row each in history/history.sqlite. v2t/config.py reads and writes the same
/// database, in turn or at the same time.
public struct History: Sendable {
  /// One row by column name; anything without a column of its own is kept too, in `extra`.
  public typealias Record = [String: JSONValue]

  let folder: StoreFolder
  /// The version of v2t that rows written here name.
  let version: String

  public init(in folder: StoreFolder, version: String) {
    self.folder = folder
    self.version = version
  }

  /// Adds one row and returns its id. `ts`, `host` and `version` are filled in when absent.
  @discardableResult
  public func append(_ record: Record) throws -> Int64 {
    let database = try open()
    let known: Record = ["ts": .text(Self.time()), "host": .text(Self.host), "version": .text(version)]
    try insert(known.merging(record) { _, given in given }, into: database)
    return database.lastRow
  }

  /// Every row, oldest first, without its empty columns.
  public func records() throws -> [Record] {
    let files = FileManager.default
    guard files.fileExists(atPath: folder.history.path) || files.fileExists(atPath: folder.legacyHistory.path) else { return [] }
    return try open().run("SELECT * FROM transcriptions ORDER BY id").map { row in
      var record = row
      for name in Self.flags { if case .int(let int)? = row[name] { record[name] = .bool(int != 0) } }
      if case .text(let text)? = row["extra"], case .object(let extra)? = JSONValue(json: text) {
        record["extra"] = nil
        record.merge(extra) { column, _ in column }
      }
      return record
    }
  }

  /// The database, made on first use, with every column and every row of the old transcriptions.jsonl.
  func open() throws -> Database {
    try folder.makePrivate(folder.home)
    try folder.makePrivate(folder.history.deletingLastPathComponent())
    // SQLite makes the file: made here, it could replace one another writer has just made and filled
    let database = try Database(folder.history)
    // SQLite gives its journal the same permissions
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.history.path)
    if try Self.missing(in: database).count > 0 {
      try database.transaction {
        // again, now that nobody else writes
        let missing = try Self.missing(in: database)
        if missing.count == Self.columns.count {
          let columns = Self.columns.map { "\($0.name) \($0.kind)" }.joined(separator: ", ")
          try database.run("CREATE TABLE transcriptions (id INTEGER PRIMARY KEY, \(columns))")
        } else {
          for (name, kind) in missing {
            try database.run("ALTER TABLE transcriptions ADD COLUMN \(name) \(kind.replacingOccurrences(of: " NOT NULL", with: ""))")
          }
        }
      }
    }
    try database.run("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)")
    try importLegacy(into: database)
    return database
  }

  private static func missing(in database: Database) throws -> [(name: String, kind: String)] {
    let present = Set(try database.run("PRAGMA table_info(transcriptions)").compactMap { $0["name"] })
    return columns.filter { !present.contains(.text($0.name)) }
  }

  /// Copies the lines transcriptions.jsonl has gained since the last time; the file is left alone. `meta.legacy_offset`
  /// is how many of its bytes are in the database. A v2t from before the database goes on writing the file until it is
  /// restarted, so every open looks. The rows and the new offset are written together: cut short, neither is there and the
  /// next open starts again, and of two that open at once the second finds the offset moved.
  private func importLegacy(into database: Database) throws {
    func done() throws -> Int {
      guard case .text(let text)? = try database.run("SELECT value FROM meta WHERE key = 'legacy_offset'").first?["value"] else { return 0 }
      return Int(text) ?? 0
    }
    let path = folder.legacyHistory.path
    guard let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int, try size > done() else { return }
    try database.transaction {
      let start = try done(), legacy = try FileHandle(forReadingFrom: folder.legacyHistory)
      defer { try? legacy.close() }
      try legacy.seek(toOffset: UInt64(start))
      let data = try legacy.readToEnd() ?? Data()
      guard let end = data.lastIndex(of: UInt8(ascii: "\n")) else { return }  // a line still being written waits
      for line in data[...end].split(separator: UInt8(ascii: "\n")) {
        guard case .object(var record)? = JSONValue(json: String(decoding: line, as: UTF8.self)),
          case .text(let ts)? = record["ts"], !ts.isEmpty
        else { continue }
        var file = false
        if case .text(let source)? = record["source"] { file = !source.isEmpty }
        if record["trigger"] == nil { record["trigger"] = file ? "file" : "hold" }
        if record["outcome"] == nil { record["outcome"] = file ? "printed" : "pasted" }
        try insert(record, into: database)
      }
      let offset = start + data[...end].count
      try database.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('legacy_offset', ?)", [.text(String(offset))])
    }
  }

  private func insert(_ record: Record, into database: Database) throws {
    let known = Set(Self.columns.map(\.name))
    var row = record.filter { known.contains($0.key) }
    let extra = record.filter { !known.contains($0.key) && $0.key != "id" }
    if !extra.isEmpty { row["extra"] = .object(extra) }
    let names = row.keys.sorted()
    let marks = Array(repeating: "?", count: names.count).joined(separator: ", ")
    try database.run("INSERT INTO transcriptions (\(names.joined(separator: ", "))) VALUES (\(marks))", names.map { row[$0]! })
  }

  /// A time as `ts` holds it.
  public static func time(_ date: Date = Date()) -> String {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(identifier: "UTC")
    format.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'+00:00'"
    return format.string(from: date)
  }

  /// When a row says it was, nil where that is no time.
  public static func date(of record: Record) -> Date? {
    guard case .text(let text)? = record["ts"] else { return nil }
    let format = ISO8601DateFormatter()
    if let date = format.date(from: text) { return date }
    format.formatOptions.insert(.withFractionalSeconds)
    return format.date(from: text)
  }

  /// gethostname, as Python asks: `ProcessInfo.hostName` may wait for the network.
  private static let host: String = {
    var name = [CChar](repeating: 0, count: 256)
    gethostname(&name, name.count - 1)
    return String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
  }()

  /// v2t/config.py's HISTORY_COLUMNS, which says what each is.
  static let columns: [(name: String, kind: String)] = [
    ("ts", "TEXT NOT NULL"), ("trigger", "TEXT"), ("source", "TEXT"), ("device", "TEXT"), ("sample_rate", "INTEGER"),
    ("audio_s", "REAL"), ("rms", "REAL"), ("peak", "REAL"), ("zero_frac", "REAL"), ("loud_frac", "REAL"),
    ("level_warning", "TEXT"), ("backend", "TEXT"), ("model", "TEXT"), ("streamed", "INTEGER"), ("stt_s", "REAL"),
    ("cleanup_engine", "TEXT"), ("cleanup_model", "TEXT"), ("mode", "TEXT"), ("app", "TEXT"), ("processing_mode", "TEXT"),
    ("cleanup_chunks", "INTEGER"), ("cleanup_guarded", "INTEGER"), ("cleanup_limited", "INTEGER"), ("cleanup_s", "REAL"),
    ("replacements", "INTEGER"), ("paste_s", "REAL"), ("raw", "TEXT"), ("clean", "TEXT"), ("outcome", "TEXT"),
    ("host", "TEXT"), ("version", "TEXT"), ("extra", "TEXT"),
  ]
  /// Columns that hold 0 or 1 for false or true.
  static let flags = ["streamed"]
}
