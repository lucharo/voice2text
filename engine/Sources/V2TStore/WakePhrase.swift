/// The words that start a hands-free dictation (v2t/wake.py).
public enum WakePhrase {
  /// Whether `text` opens with `phrase`, or something as close to it as one sound misheard: "stop dictating" for "start
  /// dictating". Measured with utils/wake_word/measure.py.
  public static func opens(_ text: String, with phrase: String) -> Bool {
    let wanted = words(in: phrase), heard = words(in: text)
    guard !wanted.isEmpty else { return false }
    let (first, all): ([UnicodeScalar], [UnicodeScalar])
    if phrase.unicodeScalars.contains(where: isUnspaced) {
      // the phrase runs straight into what follows, with no space to tell where it ends
      all = Array(wanted.joined().unicodeScalars)
      first = Array(heard.joined().unicodeScalars.prefix(all.count))
      guard first.count == all.count else { return false }
    } else {
      guard heard.count >= wanted.count else { return false }
      all = Array(wanted.joined(separator: " ").unicodeScalars)
      first = Array(heard.prefix(wanted.count).joined(separator: " ").unicodeScalars)
    }
    return first == all || 2 * Double(alike(first[...], all[...])) / Double(first.count + all.count) >= 0.75
  }

  /// `text` without the phrase it opens with and the punctuation after that; all of it where it opens with something else.
  /// "Dictate, buy milk." gives "buy milk.", and "Dictate -5 degrees" keeps its sign.
  public static func remove(_ phrase: String, from text: String) -> String {
    guard opens(text, with: phrase) else { return text }
    let scalars = Array(text.unicodeScalars), spans = spans(in: scalars), wanted = words(in: phrase)
    var end = 0
    if phrase.unicodeScalars.contains(where: isUnspaced) {
      var left = wanted.joined().unicodeScalars.count  // as many letters as the phrase has, misheard or not
      for n in spans.joined() where left > 0 {
        left -= scalars[n].properties.lowercaseMapping.unicodeScalars.count  // as `words` counts them: two for "İ"
        end = n + 1
      }
      while end < scalars.count, isMark(scalars[end]) { end += 1 }  // written on the last letter
    } else {
      guard spans.count >= wanted.count else { return text }
      end = spans[wanted.count - 1].upperBound
    }
    let separators = Set(" \t,.;:!?–—、。，：！？".unicodeScalars)
    while true {
      let start = end
      while end < scalars.count, separators.contains(scalars[end]) { end += 1 }
      let dashes = scalars[end...].prefix { $0 == "-" }.count, next = end + dashes
      let isSign = dashes > 0 && next < scalars.count && scalars[next].properties.generalCategory == .decimalNumber
      end += isSign ? dashes - 1 : dashes
      if end == start { break }
    }
    var rest = String.UnicodeScalarView()
    rest.append(contentsOf: scalars[end...])
    return String(rest)
  }

  /// How many letters `a` and `b` share, in order: the longest run they have in common, then the same on both sides of it
  /// (Python's difflib).
  private static func alike(_ a: ArraySlice<UnicodeScalar>, _ b: ArraySlice<UnicodeScalar>) -> Int {
    var best = (a: a.startIndex, b: b.startIndex, count: 0)
    for i in a.indices {
      for j in b.indices {
        let count = zip(a[i...], b[j...]).prefix { $0 == $1 }.count
        if count > best.count { best = (i, j, count) }
      }
    }
    guard best.count > 0 else { return 0 }
    return best.count + alike(a[..<best.a], b[..<best.b]) + alike(a[(best.a + best.count)...], b[(best.b + best.count)...])
  }

  /// Why `phrase` cannot be one, or nil when it can: it has to be said in one breath.
  static func problem(with phrase: String) -> String? {
    let words = words(in: phrase)
    if words.isEmpty { return "wake.phrase must have at least one letter or digit" }
    if phrase.unicodeScalars.contains(where: isUnspaced), words.joined().unicodeScalars.count > 8 {
      return "wake.phrase must be at most 8 characters, to be said in one breath"
    }
    return words.count > 4 ? "wake.phrase must be at most 4 words, to be said in one breath" : nil
  }

  /// Words in any script, in lower case and without punctuation.
  static func words(in text: String) -> [String] {
    let scalars = Array(text.lowercased().unicodeScalars)
    return spans(in: scalars).map { span in
      var word = String.UnicodeScalarView()
      word.append(contentsOf: scalars[span])
      return String(word)
    }
  }

  /// Where each word is. An accent written as a mark of its own stays with its letter.
  private static func spans(in scalars: [UnicodeScalar]) -> [Range<Int>] {
    var spans: [Range<Int>] = [], start: Int?
    for (n, scalar) in scalars.enumerated() {
      if isLetterOrNumber(scalar) || (start != nil && isMark(scalar)) {
        start = start ?? n
      } else if let first = start {
        spans.append(first..<n)
        start = nil
      }
    }
    return start.map { spans + [$0..<scalars.count] } ?? spans
  }

  /// Python's `isalnum`.
  private static func isLetterOrNumber(_ scalar: UnicodeScalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
    default: scalar.properties.numericType != nil
    }
  }

  private static func isMark(_ scalar: UnicodeScalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .nonspacingMark, .spacingMark, .enclosingMark: true
    default: false
    }
  }

  /// Scripts written without spaces between words: Chinese, Japanese kana, Thai, Lao, Khmer and Myanmar.
  private static func isUnspaced(_ scalar: UnicodeScalar) -> Bool {
    switch scalar.value {
    case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x2E80...0x2FDF, 0x3040...0x30FF, 0x3400...0x4DBF,
      0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3134F:
      true
    default: false
    }
  }
}
