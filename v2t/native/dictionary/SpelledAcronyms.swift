import Foundation

/// Spelled-out acronyms, as the Mac engine joins them (v2t/config.py `join_spelled_acronyms`, #160): two or more
/// single capital letters separated by spaces, dots, hyphens or dot-and-space ("C L I", "F.A.Q.", "C-L-I",
/// "A. I."), with an optional plural or possessive s on the last ("F A Qs", "C L I's"), written as one word before
/// the dictionary's replacements, so the iPhone and the Mac treat a synced entry alike. A line-for-line port: the
/// two must give the same text, and the Python tests' cases are repeated in ios/Tests/SpelledAcronymsTests.swift.
enum SpelledAcronyms {
  // A run that ends inside a word ("C L I'm") is left whole rather than joined short of that word ("CL I'm"):
  // without a full stop or an s to end it, no letter may follow it.
  private static let spelled = try! NSRegularExpression(pattern:
    #"(?<![\w.'’-])([A-Z](?:(?:\. |[ .-])[A-Z])+)"# +
    #"(?:(s['’]?|['’]s)(?![\w'’-])|(\.)(?![\w'’-])"# +
    #"|(?![\w'’-])(?!(?:\. |[ .-])[A-Z](?![a-z])))"#)
  /// Verbs that follow "I" the pronoun but not an acronym ("the C L I I think"), even in a question ("does the
  /// C L I mean"), so not do, have, want or the modals.
  private static let afterPronoun: Set<String> = ["think", "guess", "mean", "feel", "believe", "wonder", "remember", "am"]
  private static let capital = try! NSRegularExpression(pattern: "[A-Z]")
  private static let followingWord = try! NSRegularExpression(pattern: #"^\s+([\w'’]+)"#)
  private static let midSentence = try! NSRegularExpression(pattern: #"^\s*[a-z,;:]"#)
  private static let closingQuote = try! NSRegularExpression(pattern: #"^["”)\]]"#)
  private static let loneLowercase = try! NSRegularExpression(pattern: #"(?<![\w'’])[a-z](?![\w'’])"#)

  /// "C L I" -> "CLI", "F.A.Q." -> "FAQ", "F A Qs" -> "FAQs". Left alone: runs of "I" only ("I I think"); an "I"
  /// that starts a clause ("the C L I I think" -> "the CLI I think") or a sentence ("I S S H in" -> "I SSH in"); and
  /// letters spaced with full stops unless one ends them ("A. I." joins, "option B. C was" does not). A dotted
  /// acronym drops its last full stop before a lowercase word or a comma and keeps it at the end of the text or a
  /// quote; before a capital or a digit that stop may end a sentence, so the acronym stays as written. A
  /// replacement's heard side (`sentenceStops` false) always drops it.
  static func join(_ text: String, sentenceStops: Bool = true) -> String {
    let ns = text as NSString
    var out = ""
    var last = 0
    for match in spelled.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
      out += joined(match, in: ns, sentenceStops: sentenceStops)
      last = match.range.location + match.range.length
    }
    return out + ns.substring(from: last)
  }

  private static func joined(_ match: NSTextCheckingResult, in text: NSString, sentenceStops: Bool) -> String {
    func group(_ i: Int) -> String { match.range(at: i).location == NSNotFound ? "" : text.substring(with: match.range(at: i)) }
    let whole = text.substring(with: match.range)
    let run = group(1), plural = group(2)
    var dot = group(3)
    let letters = capital.matches(in: run, range: NSRange(location: 0, length: (run as NSString).length)).map { (run as NSString).substring(with: $0.range) }
    let rest = text.substring(from: match.range.location + match.range.length)
    if Set(letters) == ["I"] { return whole }
    let start = trimmingTrailingWhitespace(text.substring(to: match.range.location))
    if sentenceStops, run.hasPrefix("I "), letters.count > 2, start.isEmpty || ".!?".contains(start.last!) {
      // "I S S H into the server": a sentence's own I, then the acronym
      return "I " + join(String(whole.dropFirst(2)), sentenceStops: sentenceStops)
    }
    if plural.isEmpty && dot.isEmpty {
      if let cutRange = run.range(of: ". ", options: .backwards) {  // perhaps a sentence ending, then a one-letter word
        let cut = run.index(after: cutRange.lowerBound)
        if run[..<cut].contains(". ") { return whole }
        return join(String(run[..<cut]), sentenceStops: sentenceStops) + run[cut...]
      }
      let next = firstGroup(followingWord, in: rest)
      if run.hasSuffix(" I"), run.hasSuffix(" I I") || next.map({ afterPronoun.contains($0.lowercased()) }) == true {
        return join(String(run.dropLast(2)), sentenceStops: sentenceStops) + " I"
      }
    }
    if !dot.isEmpty, run.contains("."), plural.isEmpty {  // the acronym's own full stop
      if !sentenceStops || matches(midSentence, rest) {
        dot = ""  // mid-sentence: "the U.S. office" -> "the US office"
      } else if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !matches(closingQuote, rest) {
        return whole  // "the U.S. Congress" or "the F.A.Q. Then": unclear
      }
    }
    return letters.joined() + plural + dot
  }

  /// Each replacement's pattern: the heard side literally, and also as `join` writes it when it is spelled out, with
  /// one-letter words capitalised first, so "a b testing => A/B testing" also matches "AB testing" and
  /// "U.S. => United States" matches "US" (v2t/config.py `apply_replacements`).
  static func heardPattern(_ heard: String) -> String {
    let literal = NSRegularExpression.escapedPattern(for: heard)
    let ns = heard as NSString
    var letters = ""
    var last = 0
    for m in loneLowercase.matches(in: heard, range: NSRange(location: 0, length: ns.length)) {
      letters += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + ns.substring(with: m.range).uppercased()
      last = m.range.location + m.range.length
    }
    letters += ns.substring(from: last)
    let spelledOut = join(letters, sentenceStops: false)
    return spelledOut == letters ? literal : "(?:\(NSRegularExpression.escapedPattern(for: spelledOut))|\(literal))"
  }

  private static func trimmingTrailingWhitespace(_ s: String) -> String {
    var s = Substring(s)
    while let c = s.last, c.isWhitespace { s = s.dropLast() }
    return String(s)
  }

  private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
    re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
  }

  private static func firstGroup(_ re: NSRegularExpression, in s: String) -> String? {
    guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) else { return nil }
    return (s as NSString).substring(with: m.range(at: 1))
  }
}
