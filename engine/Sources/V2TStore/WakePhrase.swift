/// The words that start a hands-free dictation (v2t/wake.py).
enum WakePhrase {
  /// Why `phrase` cannot be one, or nil when it can: it has to be said in one breath.
  static func problem(with phrase: String) -> String? {
    let words = words(in: phrase)
    if words.isEmpty { return "wake.phrase must have at least one letter or digit" }
    if phrase.unicodeScalars.contains(where: isUnspaced), words.joined().unicodeScalars.count > 8 {
      return "wake.phrase must be at most 8 characters, to be said in one breath"
    }
    return words.count > 4 ? "wake.phrase must be at most 4 words, to be said in one breath" : nil
  }

  /// Words in any script, in lower case and without punctuation. An accent written as a mark of its own stays with its
  /// letter.
  static func words(in text: String) -> [String] {
    var words: [String] = [], word = String.UnicodeScalarView()
    for scalar in text.lowercased().unicodeScalars {
      if isLetterOrNumber(scalar) || (!word.isEmpty && isMark(scalar)) {
        word.append(scalar)
      } else if !word.isEmpty {
        words.append(String(word))
        word.removeAll()
      }
    }
    return word.isEmpty ? words : words + [String(word)]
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
