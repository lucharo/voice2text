import CoreGraphics
import Foundation
import Testing
@testable import V2TKeyboardCore

/// œ, æ and ß have no base letter: the lexicon keys them spelled out ("coeur"), so typing and swiping must too.
struct SpelledOutLetterTests {
  let layout = KeyboardLayout(width: 402, language: .french)

  func lexicon() throws -> Lexicon { try Lexicon.build([("cœur", 10), ("cour", 1000), ("cure", 500)], language: "fr") }

  /// œ picked from the o key's long press is both letters, so "cœur" is an exact match and costs nothing.
  @Test func aLongPressedLigatureMatchesItsWordExactly() throws {
    let typed = taps("c", layout) + [TypedKey("œ")] + taps("ur", layout)
    let best = try #require(Suggester(lexicons: [try lexicon()], layout: layout).search(typed).min { $0.cost < $1.cost })
    #expect(String(decoding: best.prefix, as: UTF8.self) == "coeur")
    #expect(best.cost == 0)
  }

  /// A swipe through c, o, e, u, r decodes to "cœur".
  @Test func aSwipeThroughTheSpelledOutLettersFindsTheLigatureWord() throws {
    var rng = SeededRandom(state: 2)
    let trace = try #require(syntheticTrace("coeur", layout: layout, jitter: 0, rng: &rng))
    #expect(SwipeDecoder(lexicon: try lexicon(), layout: layout).decode(trace).first?.word == "cœur")
  }
}
