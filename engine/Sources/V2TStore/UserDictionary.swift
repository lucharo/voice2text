import Foundation

/// The user's dictionary.txt: words to spell exactly, and what to write where something else is heard. v2t/config.py
/// reads and writes the same file.
public struct UserDictionary: Sendable {
  /// For `SpeechModel.favour` and the cleanup's vocabulary, in the file's order.
  public var terms: [String] = []
  public var replacements: [(heard: String, written: String)] = []

  init(_ text: String) {
    for item in DictionaryText.items(text) {
      switch item.kind {
      case .term(let term): terms.append(term)
      case .replacement(let heard, let written): replacements.append((heard, written))
      }
    }
  }

  /// The words a speech model should prefer: the terms, and what the replacements write.
  public var favoured: [String] { terms + replacements.map(\.written) }

  /// The dictionary as it is now, empty without a file.
  public static func read(in folder: StoreFolder) throws -> UserDictionary {
    UserDictionary(try text(of: folder.dictionary))
  }

  /// Changes the dictionary, holding the lock its other writers take, and returns what the file now says. Terms come
  /// first, then replacements, without duplicates; the user's own comments stay, at the top.
  @discardableResult
  public static func change(in folder: StoreFolder, _ edit: (inout UserDictionary) throws -> Void) throws -> UserDictionary {
    try folder.makePrivate(folder.home)
    return try FileLock.held(folder.dictionaryLock) {
      let old = try text(of: folder.dictionary)
      var dictionary = UserDictionary(old)
      try edit(&dictionary)
      let new = dictionary.file(replacing: old)
      try folder.write(Data(new.utf8), to: folder.dictionary)
      return UserDictionary(new)
    }
  }

  /// Adds the entries of Wispr Flow's own dictionary, the most used first.
  public mutating func add(wisprFlow file: URL) throws {
    let rows = try Database(file, toRead: true).run(
      "SELECT phrase, replacement FROM Dictionary WHERE isDeleted = 0 ORDER BY frequencyUsed DESC, phrase")
    for row in rows {
      let (phrase, replacement) = (Self.word(row["phrase"]), Self.word(row["replacement"]))
      if phrase.isEmpty { continue }
      if replacement.isEmpty || replacement == phrase { terms.append(phrase) } else { replacements.append((phrase, replacement)) }
    }
  }

  private static func word(_ value: JSONValue?) -> String {
    guard case .text(let text)? = value else { return "" }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// A cleaned dictation as it is pasted (`DictionaryText.finish`), and the replacements that changed it, as
  /// `heard => written`.
  public func apply(to text: String) -> (text: String, fired: [String]) {
    DictionaryText.finish(text, replacements)
  }

  /// `text` with the quotation marks said aloud written already, unless a replacement would then not be made by `apply`:
  /// one for "quote unquote" itself, or for words that a mark comes between.
  public func quoted(_ text: String) -> String {
    let joined = SpelledAcronyms.join(text), marked = SpokenQuotes.write(joined)
    let fired = [joined, marked].map { DictionaryText.apply(replacements, to: $0).fired }
    return fired[0] == fired[1] ? marked : text
  }

  /// Unreadable text is an error, never an empty dictionary: `change` would write that over the user's words.
  private static func text(of file: URL) throws -> String {
    guard FileManager.default.fileExists(atPath: file.path) else { return "" }
    return try String(contentsOf: file, encoding: .utf8)
  }

  func file(replacing old: String) -> String {
    let header = Set(Self.header.split(separator: "\n"))
    var lines = [Self.header]
    for line in old.split(whereSeparator: \.isNewline)
    where line.drop(while: \.isWhitespace).hasPrefix("#") && !header.contains(line) {
      lines.append(String(line))
    }
    var seen = Set<[UnicodeScalar]>()
    lines += terms.filter { seen.insert(DictionaryText.folded($0)).inserted }
    lines += replacements.map { "\($0.heard) => \($0.written)" }.filter { seen.insert(DictionaryText.folded($0)).inserted }
    return lines.joined(separator: "\n") + "\n"
  }

  /// v2t/config.py's DICTIONARY_HEADER.
  static let header = """
    # v2t dictionary — one entry per line. Two kinds:
    #   Term                 a name, product or jargon the recogniser gets wrong;
    #                        the cleanup model is told to spell it exactly like this
    #   heard => written     an exact replacement applied after cleanup (case-insensitive)
    # Lines starting with # are ignored. `v2t dictionary import-wispr` merges Wispr Flow's.

    """
}
