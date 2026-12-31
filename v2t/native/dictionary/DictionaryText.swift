import Foundation

/// What a dictionary file says and does to a text, with nothing of Apple's beyond Foundation: `PersonalDictionary` uses
/// it in the Mac app, the iPhone app and the keyboard, and the Mac engine in Swift (engine/Sources/V2TStore) everywhere.
enum DictionaryText {
  /// One usable line of the file: a term, or a replacement. Comments, blanks and a replacement missing a side
  /// are not items, as in the Mac app.
  struct Item: Identifiable, Equatable {
    enum Kind: Equatable { case term(String), replacement(heard: String, written: String) }
    /// The line as stored, which identifies it for removal.
    let line: String
    let kind: Kind
    var id: String { line }
    /// Lines with one key are one entry, as `addTerm` and `addReplacement` judge duplicates: a term by its text, a
    /// replacement by what is heard, both ignoring case. Only the first line of a key is used, for dictation and
    /// for iCloud sync alike, so a device that downloads the dictionary behaves as the one that wrote it.
    var key: String {
      switch kind {
      case .term(let t): "term:" + t.lowercased()
      case .replacement(let heard, _): "replace:" + heard.lowercased()
      }
    }
  }

  static func items(_ text: String) -> [Item] { text.split(whereSeparator: \.isNewline).compactMap(item) }

  /// One line of the file as an item, nil for a comment, a blank or a replacement missing a side.
  static func item(_ raw: some StringProtocol) -> Item? {
    let line = raw.trimmingCharacters(in: .whitespaces)
    if line.isEmpty || line.hasPrefix("#") { return nil }
    guard let r = line.range(of: "=>") else { return Item(line: line, kind: .term(line)) }
    let heard = line[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
    let written = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
    return heard.isEmpty || written.isEmpty ? nil : Item(line: line, kind: .replacement(heard: heard, written: written))
  }

  /// Each entry's line by key; of two lines with one key, the first, as everywhere else.
  static func entryLines(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    for raw in text.split(whereSeparator: \.isNewline) {
      guard let item = item(raw) else { continue }
      if out[item.key] == nil { out[item.key] = item.line }
    }
    return out
  }

  /// What v2t does last to every dictation, cleaned or not, on the Mac and the iPhone alike: spelled-out acronyms are
  /// joined ("C L I" -> "CLI", #160), the replacements made, and quotation marks said aloud written (#493). Those come
  /// last, so that a replacement for "quote unquote" itself wins and any other finds its words with no mark between.
  static func finish(_ text: String, _ replacements: [(heard: String, written: String)]) -> (text: String, fired: [String]) {
    let (replaced, fired) = apply(replacements, to: SpelledAcronyms.join(text))
    return (SpokenQuotes.write(replaced), fired)
  }

  /// The replacements applied to `input`, and those that changed it as `heard => written`, in the order they ran.
  ///
  /// Of two with one heard side, ignoring case, the first is used. Each applies to the text the previous ones left, so
  /// their order matters. iCloud sync gives each device the same rules but not the same file order, so the order is
  /// fixed here instead: the longest heard side first, so "new york => NYC" wins over "york => Yorkshire", then
  /// alphabetically. Python orders them the same way (v2t/config.py `ordered_replacements`), so length and order are
  /// counted as Python counts them: in Unicode scalars and by their values, not in characters ("á" written as "a" and an
  /// accent is two). A heard side written as spelled-out letters also matches them joined
  /// (`SpelledAcronyms.heardPattern`), since the dictation's own spelled-out acronyms are joined before this runs, as in
  /// Python (`apply_replacements`).
  private static func apply(_ replacements: [(heard: String, written: String)], to input: String) -> (text: String, fired: [String]) {
    var seen = Set<[UnicodeScalar]>()
    let ordered = replacements.filter { seen.insert(folded($0.heard)).inserted }.sorted { a, b in
      let (x, y) = (a.heard.unicodeScalars, b.heard.unicodeScalars)
      if x.count != y.count { return x.count > y.count }
      return folded(a.heard).lexicographicallyPrecedes(folded(b.heard))
    }
    var out = input, fired: [String] = []
    for (heard, written) in ordered {
      let pattern = "(?<!\\w)" + SpelledAcronyms.heardPattern(heard) + "(?!\\w)"
      guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
      let changed = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: NSRegularExpression.escapedTemplate(for: written))
      if !changed.unicodeScalars.elementsEqual(out.unicodeScalars) { fired.append("\(heard) => \(written)") }
      out = changed
    }
    return (out, fired)
  }

  /// A word ignoring case, one code point at a time as Python compares text: Swift takes "é" and "e" with an accent of
  /// its own for the same.
  static func folded(_ word: String) -> [UnicodeScalar] { Array(word.lowercased().unicodeScalars) }
}
