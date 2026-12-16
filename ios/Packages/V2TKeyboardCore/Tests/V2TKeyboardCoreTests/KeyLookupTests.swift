import Foundation
import Testing
@testable import V2TKeyboardCore

/// The lookups a key runs hundreds of times take shortcuts for plain words; each must answer as the long way does.
struct KeyLookupTests {
  @Test func foldExtendsAgreesWithFold() {
    let words = ["", "a", "ab", "abc", "Abc", "i'm", "I’m", "año", "ano", "cómo", "co\u{301}mo", "éa", "ña", "nñ", "x-ray", "'tis", "12ab", "İb", "straße", "@a", "[a", "日本"]
    let prefixes = words.map { Lexicon.fold($0) } + [[97], [99, 111], [110], [105]]
    for w in words {
      let folded = Lexicon.fold(w)
      for p in prefixes {
        #expect(Lexicon.foldExtends(w, p) == (folded.count > p.count && folded.starts(with: p)), "\(w) after \(p)")
      }
    }
  }

  @Test func normalizeKeepsItsRules() {
    let long = String(repeating: "a", count: PersonalLanguageModel.maxWordLength)
    let cases: [(String, String?)] = [("hello", "hello"), ("Hello", "hello"), (" hello ", "hello"), ("don’t", "don't"), ("'tis", nil), ("dogs'", nil),
                                      ("", nil), ("a1", nil), ("x-ray", nil), ("Año", "año"), (long, long), (long + "a", nil)]
    for (word, want) in cases { #expect(PersonalLanguageModel.normalize(word) == want, "\(word)") }
  }

  @Test func childrenAreThePrefixRangesOfEachNextLetter() throws {
    let lex = try Fixtures.english.get()
    for prefix in ["", "a", "q", "th", "str", "zz", "hello"].map({ Array($0.utf8) }) {
      let range = lex.prefixRange(prefix)
      let want = (UInt8(97)...122).compactMap { b -> (UInt8, Range<Int>)? in
        let r = lex.prefixRange(prefix + [b], in: range)
        return r.isEmpty ? nil : (b, r)
      }
      let got = lex.children(prefix, in: range)
      #expect(got.map(\.letter) == want.map(\.0), "after \(prefix)")
      #expect(got.map(\.range) == want.map(\.1), "after \(prefix)")
    }
  }
}
