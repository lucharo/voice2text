import Foundation
import Testing

@testable import V2TStore

/// golden.json holds what v2t's Python does with the same made-up files (golden_store.py).
struct Golden: Decodable {
  struct Dictionary: Decodable {
    struct Text: Decodable { let spoken: String, written: String, fired: [String] }
    struct Entries: Decodable { let terms: [String], replacements: [[String]] }
    let text: String?, terms: [String], replacements: [[String]], texts: [Text], add: Entries, after: String
  }
  struct History: Decodable {
    let grown: [String], after: [[V2TStore.History.Record]], added: [V2TStore.History.Record], records: [V2TStore.History.Record]
  }
  let dictionaries: [Dictionary], histories: [History]

  static let shared = try! JSONDecoder().decode(
    Golden.self, from: Data(contentsOf: Bundle.module.url(forResource: "golden", withExtension: "json")!))
}

@Test func findsTheFolderWherePythonDoes() {
  func home(_ environment: [String: String]) -> String { StoreFolder(environment: environment).home.path }
  #expect(home(["HOME": "/me", "XDG_CONFIG_HOME": "/xdg", "V2T_HOME": "/v2t"]) == "/v2t")
  #expect(home(["HOME": "/me", "XDG_CONFIG_HOME": "/xdg", "V2T_HOME": ""]) == "/xdg/v2t")
  #expect(home(["HOME": "/me"]) == "/me/.v2t")
  #expect(home(["HOME": "/me", "V2T_HOME": "~/voice"]) == "/me/voice")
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
        #expect(written == text.written)
        #expect(fired == text.fired)
      }
      try UserDictionary.change(in: folder) {
        $0.terms += case_.add.terms
        $0.replacements += case_.add.replacements.map { ($0[0], $0[1]) }
      }
      #expect(try String(contentsOf: folder.dictionary, encoding: .utf8) == case_.after)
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
    let python = try Python.start(
      """
      for n in range(200):
          with config.dictionary_lock():
              terms, replacements = config.read_dictionary()
              config.write_dictionary(terms + [f"python{n}"], replacements)
      """, home: folder.home)
    var swift = 0
    while python.isRunning || swift < 200 {
      try UserDictionary.change(in: folder) { $0.terms.append("swift\(swift)") }
      swift += 1
    }
    #expect(python.terminationStatus == 0)
    let terms = try UserDictionary.read(in: folder).terms
    #expect(Set(terms) == Set((0..<200).map { "python\($0)" } + (0..<swift).map { "swift\($0)" }))
    #expect(try Python.run("print(len(config.read_dictionary()[0]))", home: folder.home) == "\(terms.count)\n")
  }
}
