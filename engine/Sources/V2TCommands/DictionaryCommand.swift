import ArgumentParser
import Foundation
import V2TStore

struct DictionaryCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "dictionary", abstract: "Names and jargon to spell right, and what to write in place of something else.",
    subcommands: [Show.self, Add.self, ImportWispr.self, Apply.self], defaultSubcommand: Show.self)

  struct Show: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List the terms and replacements.")

    func run() throws {
      let console = Console.current, dictionary = try UserDictionary.read(in: console.folder)
      let lines = dictionary.terms + dictionary.replacements.map { "\($0.heard) => \($0.written)" }
      guard !lines.isEmpty else {
        throw console.end("empty — add with `v2t dictionary add <term>` or edit \(console.folder.dictionary.path)")
      }
      lines.forEach(console.say)
    }
  }

  struct Add: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Add a term, or 'heard => written'.")

    @Argument var entry: [String]

    func run() throws {
      let console = Console.current, entry = entry.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
      try UserDictionary.change(in: console.folder) { dictionary in
        guard let arrow = entry.range(of: "=>") else { return dictionary.terms.append(entry) }
        let sides = [entry[..<arrow.lowerBound], entry[arrow.upperBound...]].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        dictionary.replacements.append((sides[0], sides[1]))
      }
      console.say("added to \(console.folder.dictionary.path)")
    }
  }

  struct ImportWispr: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Add the dictionary of Wispr Flow on this Mac.")

    @Option(help: "Wispr Flow's database, where it is not in its usual place.") var db: String?

    func run() throws {
      let console = Console.current
      let file = db.map(URL.init(typed:)) ?? console.folder.user.appendingPathComponent("Library/Application Support/Wispr Flow/flow.sqlite")
      guard FileManager.default.fileExists(atPath: file.path) else { throw console.end("Wispr Flow database not found: \(file.path)") }
      var before = 0
      let now = try UserDictionary.change(in: console.folder) { dictionary in
        before = dictionary.terms.count + dictionary.replacements.count
        try dictionary.add(wisprFlow: file)
      }
      let (terms, replacements) = (now.terms.count, now.replacements.count)
      console.say(
        "imported \(terms + replacements - before) new entries from Wispr Flow "
          + "(\(terms) terms, \(replacements) replacements in \(console.folder.dictionary.path))")
    }
  }

  struct Apply: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Make the replacements in a transcript, and say which there were.")

    @Argument(help: "A text file; standard input without one.") var file: String?

    func run() throws {
      let console = Console.current, dictionary = try UserDictionary.read(in: console.folder)
      var data = Data()
      if let file = file.map(URL.init(typed:)) {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder), !isFolder.boolValue else {
          throw console.end("no such file: \(file.path)")
        }
        data = try Data(contentsOf: file)
      } else {
        data = console.input()
      }
      guard let text = String(data: data, encoding: .utf8) else { throw console.end("that is not text in UTF-8") }
      let (written, fired) = dictionary.apply(to: text)
      console.output(written)
      console.warn("\(fired.count) of \(dictionary.replacements.count) replacements fired" + (fired.isEmpty ? "" : ": " + fired.joined(separator: ", ")))
    }
  }
}

extension URL {
  /// A path as the user types it, perhaps with `~`.
  init(typed path: String) { self.init(fileURLWithPath: (path as NSString).expandingTildeInPath) }
}
