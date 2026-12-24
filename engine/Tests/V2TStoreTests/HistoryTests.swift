import Foundation
import Testing

@testable import V2TStore

private let row: History.Record = ["raw": "one", "clean": "One.", "streamed": true, "audio_s": 2.5, "mood": ["a": 1]]

/// The row as Python's `append_history` takes it.
private let pythonRow = #"config.append_history({"raw": "one", "clean": "One.", "streamed": True, "audio_s": 2.5, "mood": {"a": 1}})"#

extension JSONValue: ExpressibleByDictionaryLiteral {
  public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(.init(uniqueKeysWithValues: elements)) }
}

/// Records as JSON gives them back, where 2.0 and 2 are one number.
private func plain(_ records: [History.Record]) throws -> [History.Record] {
  try JSONDecoder().decode([History.Record].self, from: JSONEncoder().encode(records))
}

private func grow(_ file: URL, by text: String) throws {
  try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
  let old = (try? Data(contentsOf: file)) ?? Data()
  try (old + Data(text.utf8)).write(to: file)
}

@Test func keepsAHistoryAsPythonDoes() throws {
  for case_ in Golden.shared.histories {
    try withStore { folder in
      let history = History(in: folder, version: "test")
      #expect(try history.records() == [])
      for (text, after) in zip(case_.grown, case_.after) {
        try grow(folder.legacyHistory, by: text)
        #expect(try plain(history.records()) == after)
        #expect(try plain(history.records()) == after)  // nothing is imported twice
      }
      for record in case_.added { try history.append(record) }
      #expect(try plain(history.records()) == case_.records)
      #expect(try permissions(folder.history) == 0o600)
      #expect(try permissions(folder.history.deletingLastPathComponent()) == 0o700)
    }
  }
}

@Test func fillsInWhenAndWhereARowWasWritten() throws {
  try withStore { folder in
    let history = History(in: folder, version: "0.9")
    #expect(try history.append(["raw": "one"]) == 1)
    #expect(try history.append(["raw": "two", "version": "mine"]) == 2)
    let records = try history.records()
    #expect(records.map { $0["version"] } == ["0.9", "mine"])
    guard case .text(let ts)? = records[0]["ts"], case .text(let host)? = records[0]["host"] else { return #expect(Bool(false)) }
    #expect(ts.hasSuffix("+00:00"))
    let written = try #require(ISO8601DateFormatter().date(from: ts))
    #expect(abs(written.timeIntervalSinceNow) < 60)
    #expect(!host.isEmpty)
  }
}

@Test func addsTheColumnsAnOlderDatabaseLacks() throws {
  try withStore { folder in
    try FileManager.default.createDirectory(at: folder.history.deletingLastPathComponent(), withIntermediateDirectories: true)
    let old = try Database(folder.history)
    try old.run("CREATE TABLE transcriptions (id INTEGER PRIMARY KEY, ts TEXT NOT NULL, raw TEXT, later TEXT)")
    try old.run("INSERT INTO transcriptions (ts, raw, later) VALUES ('2025', 'old', 'a newer column')")
    let history = History(in: folder, version: "test")
    try history.append(["ts": "2026", "host": "a-mac", "raw": "new", "app": "Notes"])
    #expect(
      try history.records() == [
        ["id": 1, "ts": "2025", "raw": "old", "later": "a newer column"],
        ["id": 2, "ts": "2026", "host": "a-mac", "version": "test", "raw": "new", "app": "Notes"],
      ])
  }
}

/// The files as they are on disk halfway through a write, which is what a crash or a power cut leaves.
@Test func aWriteCutShortLosesNothingWrittenBefore() throws {
  try withStore { folder in
    let history = History(in: folder, version: "test")
    for n in 0..<50 { try history.append(["raw": .text("\(n) " + String(repeating: "word ", count: 500))]) }
    let before = try history.records()
    let database = try history.open()
    // so that a write reaches the file before it is finished, which macOS's own SQLite does only when asked
    for setting in ["cache_size", "cache_spill"] { try database.run("PRAGMA \(setting) = 1") }
    try database.run("BEGIN IMMEDIATE")
    try database.run("UPDATE transcriptions SET raw = 'lost' || raw")

    try withStore { crashed in
      try FileManager.default.removeItem(at: crashed.home)
      try FileManager.default.copyItem(at: folder.home, to: crashed.home)
      #expect(try Data(contentsOf: crashed.history).range(of: Data("lost".utf8)) != nil)
      #expect(try History(in: crashed, version: "test").records() == before)
    }
  }
}

@Test func anImportCutShortStartsAgain() throws {
  try withStore { folder in
    let history = History(in: folder, version: "test")
    let database = try history.open()
    try database.run("CREATE TRIGGER stop BEFORE INSERT ON transcriptions WHEN NEW.raw = 'b' BEGIN SELECT RAISE(ABORT, 'stopped'); END")
    try grow(folder.legacyHistory, by: #"{"ts": "1", "raw": "a"}"# + "\n" + #"{"ts": "2", "raw": "b"}"# + "\n")
    #expect(throws: DatabaseError.self) { try history.records() }
    #expect(try database.run("SELECT raw FROM transcriptions") == [])
    try database.run("DROP TRIGGER stop")
    #expect(try history.records().map { $0["raw"] } == ["a", "b"])
  }
}

@Test(.enabled(if: Python.path != nil)) func pythonAndSwiftTakeTurnsOnOneHistory() throws {
  try withStore { folder in
    // each makes a database, and the other finds in it exactly the columns it would have made
    let schema = "import sqlite3; print([tuple(r) for r in sqlite3.connect(config.history_path()).execute('PRAGMA table_info(transcriptions)')])"
    let history = History(in: folder, version: "test")
    try history.append(row)
    let mine = try Python.run(schema, home: folder.home)
    let its = try withStore { other in try Python.run(pythonRow + "\n" + schema, home: other.home) }
    #expect(mine == its)

    try Python.run(pythonRow, home: folder.home)
    try history.append(row)
    func said(_ record: History.Record) -> History.Record { record.filter { !["id", "ts", "host", "version"].contains($0.key) } }
    #expect(try history.records().map(said) == [row, row, row])
    let read = try Python.run("import json; print(json.dumps(config.read_history()))", home: folder.home)
    #expect(try JSONDecoder().decode([History.Record].self, from: Data(read.utf8)) == history.records())
  }
}

@Test func manyThatStartOneHistoryAtOnceLoseNothing() throws {
  for _ in 0..<30 {
    try withStore { folder in
      DispatchQueue.concurrentPerform(iterations: 8) { n in
        _ = try? History(in: folder, version: "test").append(["raw": .text("\(n)")])
      }
      let texts = try History(in: folder, version: "test").records().map { $0["raw"] }
      #expect(Set(texts) == Set((0..<8).map { JSONValue.text("\($0)") }))
    }
  }
}

@Test(.enabled(if: Python.path != nil)) func pythonAndSwiftWriteOneHistoryAtTheSameTimeAndLoseNothing() throws {
  try withStore { folder in
    let old = (0..<300).map { #"{"ts": "2025", "raw": "old\#($0)"}"# + "\n" }.joined()
    try grow(folder.legacyHistory, by: old)
    let python = try Python.start("for n in range(60): config.append_history({'raw': f'python{n}'})", home: folder.home)
    let history = History(in: folder, version: "test")
    var swift = 0
    while python.isRunning || swift < 60 {
      try history.append(["raw": .text("swift\(swift)")])
      swift += 1
    }
    #expect(python.terminationStatus == 0)
    let texts = try history.records().map { $0["raw"] }
    let expected = (0..<300).map { "old\($0)" } + (0..<60).map { "python\($0)" } + (0..<swift).map { "swift\($0)" }
    #expect(texts.count == expected.count)
    #expect(Set(texts) == Set(expected.map { JSONValue.text($0) }))
  }
}
