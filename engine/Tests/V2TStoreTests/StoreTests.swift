import Foundation
import Testing

@testable import V2TStore

/// golden.json holds what 0.9.1, the last version in Python, did with the same made-up files.
struct Golden: Decodable {
  struct Dictionary: Decodable {
    struct Text: Decodable { let spoken: String, written: String, fired: [String] }
    struct Entries: Decodable { let terms: [String], replacements: [[String]] }
    let text: String?, terms: [String], replacements: [[String]], texts: [Text], add: Entries, after: String
  }
  struct History: Decodable {
    let grown: [String], after: [[V2TStore.History.Record]], added: [V2TStore.History.Record], records: [V2TStore.History.Record]
  }
  struct Settings: Decodable { let text: String?, set: [[String]], values: V2TStore.History.Record?, after: String? }
  struct AppMode: Decodable { let text: String?, set: [[String]], name: String?, bundle: String?, cleans: Bool, why: String }
  struct RawApps: Decodable { let names: Set<String>, bundles: Set<String> }
  struct Hotkeys: Decodable {
    let keys: [String: Int], flags: [String: UInt64], held: [String], reserved: [String: String], languages: [String]
  }
  struct WakePhrase: Decodable {
    struct Text: Decodable { let text: String, opens: Bool, rest: String }
    let phrase: String, texts: [Text]
  }
  struct Sound: Decodable {
    struct Part: Decodable { let seconds: Double, loud: Float, on: String }
    struct Speech: Decodable { let from: Int, to: Int, floor: Double }
    let block: Int, parts: [Part], found: [Speech]
  }
  let wake_phrases: [WakePhrase], sounds: [Sound]
  let dictionaries: [Dictionary], histories: [History], settings: [Settings]
  let app_modes: [AppMode], raw_apps: RawApps, hotkeys: Hotkeys, models: [String: String]

  static let shared = try! JSONDecoder().decode(
    Golden.self, from: Data(contentsOf: Bundle.module.url(forResource: "golden", withExtension: "json")!))
}

@Test func findsTheFolderWherePythonDoes() {
  func home(_ environment: [String: String]) -> String { StoreFolder(environment: environment).home.path }
  #expect(home(["HOME": "/me", "XDG_CONFIG_HOME": "/xdg", "V2T_HOME": "/v2t"]) == "/v2t")
  #expect(home(["HOME": "/me", "XDG_CONFIG_HOME": "/xdg", "V2T_HOME": ""]) == "/xdg/v2t")
  #expect(home(["HOME": "/me"]) == "/me/.v2t")
  #expect(home(["HOME": "/me", "V2T_HOME": "~/voice"]) == "/me/voice")
  func config(_ environment: [String: String]) -> String { StoreFolder(environment: environment).config.path }
  #expect(config(["HOME": "/me"]) == "/me/.v2t/config.toml")
  #expect(config(["HOME": "/me", "V2T_CONFIG": "~/dotfiles/v2t.toml"]) == "/me/dotfiles/v2t.toml")
}

@Test func pausesTheHotkeyOnlyForAnAppThatRuns() throws {
  try withStore { folder in
    #expect(!folder.hotkeyIsPaused)
    try FileManager.default.createDirectory(at: folder.run, withIntermediateDirectories: true)
    for (text, isPaused) in [("\(getpid())\n", true), ("99999999", false), ("0", false), ("-1", false), ("not a number", false)] {
      try Data(text.utf8).write(to: folder.run.appendingPathComponent("hotkey-paused"))
      #expect(folder.hotkeyIsPaused == isPaused, "\(text)")
    }
  }
}

@Test func readsAppliesAndRewritesADictionaryAsPythonDoes() throws {
  for case_ in Golden.shared.dictionaries {
    try withStore { folder in
      if let text = case_.text { try Data(text.utf8).write(to: folder.dictionary) }
      let read = try UserDictionary.read(in: folder)
      #expect(read.terms == case_.terms)
      #expect(read.replacements.map { [$0.heard, $0.written] } == case_.replacements)
      for text in case_.texts {
        let (written, fired) = read.apply(to: text.spoken)
        #expect(Array(written.utf8) == Array(text.written.utf8))  // == takes two spellings of é for one
        #expect(fired == text.fired)
      }
      try UserDictionary.change(in: folder) {
        $0.terms += case_.add.terms
        $0.replacements += case_.add.replacements.map { ($0[0], $0[1]) }
      }
      #expect(try Data(contentsOf: folder.dictionary) == Data(case_.after.utf8))
      #expect(try permissions(folder.dictionary) == 0o600)
      #expect(try permissions(folder.home) == 0o700)
    }
  }
}

@Test func aDictionaryItCannotReadIsNeverWrittenOver() throws {
  try withStore { folder in
    let bytes = Data([0x4F, 0x72, 0xFF, 0xFE, 0x0A])  // not UTF-8
    try bytes.write(to: folder.dictionary)
    #expect(throws: (any Error).self) { try UserDictionary.change(in: folder) { $0.terms.append("Fjord") } }
    #expect(try Data(contentsOf: folder.dictionary) == bytes)
  }
}

@Test func aLinkedDictionaryStaysALink() throws {
  try withStore { folder in
    let real = folder.home.appendingPathComponent("dotfiles.txt")
    try Data("Orsolya\n".utf8).write(to: real)
    try FileManager.default.createSymbolicLink(at: folder.dictionary, withDestinationURL: real)
    try UserDictionary.change(in: folder) { $0.terms.append("Fjord") }
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folder.dictionary.path) == real.path)
    #expect(try UserDictionary.read(in: folder).terms == ["Orsolya", "Fjord"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.home.path).sorted() == ["dictionary.lock", "dictionary.txt", "dotfiles.txt"])
  }
}

@Test(.enabled(if: Python.path != nil)) func pythonAndSwiftAddWordsAtTheSameTimeAndLoseNone() throws {
  try withStore { folder in
    try UserDictionary.change(in: folder) { $0.terms = (0..<100).map { "old\($0)" } }
    let python = try Python.start(
      """
      for n in range(200):
          with config.dictionary_lock():
              terms, replacements = config.read_dictionary()
              config.write_dictionary(terms + [f"python{n}"], replacements)
      """, home: folder.home)
    var swift = 0
    var fewest = Int.max
    while python.isRunning || swift < 200 {
      fewest = min(fewest, try UserDictionary.read(in: folder).terms.count)  // never a file half written
      try UserDictionary.change(in: folder) { $0.terms.append("swift\(swift)") }
      swift += 1
    }
    #expect(python.terminationStatus == 0)
    #expect(fewest >= 100)
    let terms = try UserDictionary.read(in: folder).terms
    #expect(Set(terms) == Set((0..<100).map { "old\($0)" } + (0..<200).map { "python\($0)" } + (0..<swift).map { "swift\($0)" }))
    #expect(try Python.run("print(len(config.read_dictionary()[0]))", home: folder.home) == "\(terms.count)\n")
  }
}

@Test func savesARecordingAsItGrowsAndLeavesNoGapWhereItFailed() throws {
  try withStore { folder in
    let date = Date(timeIntervalSince1970: 1_798_106_400), saved = Unfinished(in: folder, from: date)
    let all: [Float] = [0, 1, -1, 0.5]
    func save(_ count: Int) -> [String] {
      let problems = Problems()
      saved.save({ Array(all[$0..<count]) }) { problems.add("\($0)") }
      saved.settle()
      return problems.all
    }
    #expect(save(0) == [] && Unfinished.left(in: folder) == [], "no file for a tap")
    #expect(save(2) == [])
    let file = try #require(Unfinished.left(in: folder).first)
    #expect(Unfinished.date(of: file) == date)
    #expect(try permissions(file) == 0o600 && permissions(folder.unfinished) == 0o700)
    #expect(try Array(Data(contentsOf: file)) == header + [0, 0, 0xFF, 0x7F], "as v2t's Python writes it")

    try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
    #expect(save(3).count == (geteuid() == 0 ? 0 : 1))
    #expect(save(3) == [], "it says so once")
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    // half of a try that failed
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data([9]))
    try handle.close()
    #expect(save(4) == [])
    #expect(try Unfinished.read(file)?.map { ($0 * 100).rounded() / 100 } == all)

    saved.remove()
    #expect(save(4) == [] && Unfinished.left(in: folder) == [])
  }
}
/// Of a WAV that names no length (tests/test_unfinished.py has the same).
private let header: [UInt8] =
  Array("RIFF".utf8) + [36, 0, 0, 0] + Array("WAVEfmt ".utf8)
  + [16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0x3E, 0, 0, 0, 0x7D, 0, 0, 2, 0, 16, 0] + Array("data".utf8) + [0, 0, 0, 0]
private final class Problems: @unchecked Sendable {  // read once the queue is empty
  private(set) var all: [String] = []
  func add(_ one: String) { all.append(one) }
}

@Test func takesNoOtherFileForARecording() throws {
  try withStore { folder in
    let file = folder.home.appendingPathComponent("a.wav")
    for bytes in [[], Array("RIFF".utf8), [UInt8](repeating: 0, count: 60)] {
      try Data(bytes).write(to: file)
      #expect(try Unfinished.read(file) == nil)
    }
    #expect(Unfinished.date(of: file) == nil)
  }
}
