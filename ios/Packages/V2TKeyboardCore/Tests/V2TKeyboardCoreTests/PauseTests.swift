import CoreGraphics
import Foundation
import Testing
@testable import V2TKeyboardCore

/// A long pause inside a word says a letter is missing there: autocorrect, when it changes the letters anyway, prefers
/// the word with a letter in that place (`Suggester.pauseCredit`). Letters it leaves today stay, whatever the pause.
struct PauseTests {
  static let layout = KeyboardLayout(width: 402, language: .english)
  static let context = TypingContext(before: "I think the ")

  func suggester() throws -> Suggester { Suggester(lexicons: [try Fixtures.english.get(), try Fixtures.spanish.get()], layout: Self.layout) }

  /// `word` tapped at the key centres, each key 200 ms after the one before but the one at `pause`, `long` after it.
  static func typed(_ word: String, pause: Int? = nil, long: TimeInterval = 0.4) -> [TypedKey] {
    taps(word, layout).enumerated().map { n, k in TypedKey(k.character, at: k.point, gap: n == 0 ? nil : n == pause ? long : 0.2) }
  }

  @Test(arguments: [("wuld", 1, "wild", "would"), ("duing", 2, "dying", "during"), ("yars", 1, "yard", "years"), ("lether", 2, "letter", "leather"),
                    ("friens", 5, "friend", "friends")])
  func aPauseWhereALetterIsMissingPicksTheWordWithThatLetter(word: String, pause: Int, today: String, meant: String) throws {
    let s = try suggester()
    #expect(s.autocorrection(for: Self.typed(word, pause: pause), context: Self.context) == meant)
    #expect(s.autocorrection(for: Self.typed(word), context: Self.context) == today, "an even pace")
    #expect(s.autocorrection(for: taps(word, Self.layout), context: Self.context) == today, "no times")
    s.pauseCredit = 0
    #expect(s.autocorrection(for: Self.typed(word, pause: pause), context: Self.context) == today, "the rule off")
  }

  @Test func aPauseSomewhereElseChangesNothing() throws {
    // "wuld" with the pause before the d: no word has a letter missing there that comes close
    #expect(try suggester().autocorrection(for: Self.typed("wuld", pause: 3), context: Self.context) == "wild")
  }

  @Test func aPauseOfSomeoneThinkingChangesNothing() throws {
    let s = try suggester()
    #expect(s.autocorrection(for: Self.typed("wuld", pause: 1, long: Suggester.longestPause - 0.1), context: Self.context) == "would")
    #expect(s.autocorrection(for: Self.typed("wuld", pause: 1, long: Suggester.longestPause), context: Self.context) == "wild")
  }

  @Test func aPaceNeedsThreeGaps() throws {
    let s = try suggester(), pause = Self.typed("wuld", pause: 1)
    #expect(s.longPauses(pause) == 1 << 1)
    #expect(s.longPauses(Array(pause.prefix(3))) == 0)
  }

  /// Words of the lists, a word the person kept as typed and one they have used often enough to be known: no pause at any
  /// letter changes them. "wuld" is "would" with that pause until it is taught.
  @Test func aWordThatIsListedOrTaughtStaysWhateverThePause() throws {
    let s = try suggester()
    for word in ["form", "though", "then", "diner", "sable", "pero"] {
      #expect(s.isWord(word), "\(word)")
      for n in 1..<word.count { #expect(s.autocorrection(for: Self.typed(word, pause: n), context: Self.context) == nil, "\(word) at \(n)") }
    }
    for n in 1..<4 { #expect(s.autocorrection(for: Self.typed("wuld", pause: n), learned: ["wuld"], context: Self.context) == nil) }
    let personal = PersonalLanguageModel(knownThreshold: 3)
    for _ in 0..<3 { personal.record(word: "wuld", previous: "the") }
    s.personal = personal
    for n in 1..<4 { #expect(s.autocorrection(for: Self.typed("wuld", pause: n), context: Self.context) == nil) }
  }

  /// A name, a compound and slang the lists lack, letters stretched on purpose and a word not finished yet: left alone at an
  /// even pace, so left alone with any pause.
  @Test(arguments: ["changelog", "Figma", "saaame", "catapiller", "Kubernetes", "wanre"])
  func lettersAutocorrectLeavesStayWhateverThePause(word: String) throws {
    let s = try suggester()
    #expect(s.autocorrection(for: Self.typed(word), context: Self.context) == nil)
    for n in 1..<word.count { #expect(s.autocorrection(for: Self.typed(word, pause: n), context: Self.context) == nil, "at \(n)") }
  }

  /// The word's pace moves with every key, so an early gap can stop or start being a pause: carried on from key to key,
  /// back over a delete, the answers are a fresh search's.
  @Test func aWordTypedKeyByKeyIsCorrectedAsInOneGo() throws {
    let carried = try suggester()
    let gaps: [TimeInterval?] = [nil, 0.3, 0.16, 0.2, 0.3, 0.32, 0.14, 0.31, 0.3]
    for word in ["leving", "persisent", "resored", "suddeny"] {
      let keys = taps(word, Self.layout).enumerated().map { TypedKey($0.element.character, at: $0.element.point, gap: gaps[$0.offset]) }
      let masks = (1...keys.count).map { carried.longPauses(Array(keys.prefix($0))) }
      #expect(masks.contains { $0 & 1 << 1 != 0 } && masks.last! & 1 << 1 == 0, "the first gap is a pause only while the word is short")
      // the same letters at another pace, straight after: not answered from the last ones
      let steps = (1...keys.count).map { Array(keys.prefix($0)) } + [Array(keys.dropLast())] + (1..<keys.count).map { Self.typed(word, pause: $0) } + [Self.typed(word)]
      for typed in steps {
        let fresh = try suggester()
        #expect(carried.autocorrection(for: typed, context: Self.context) == fresh.autocorrection(for: typed, context: Self.context))
        #expect(carried.ranking(for: typed, context: Self.context).afterPause == fresh.ranking(for: typed, context: Self.context).afterPause)
      }
    }
  }

  // MARK: through the engine

  func engine() throws -> (TypingEngine, FakeProxy) {
    let p = FakeProxy()
    p.text = "I think the "
    let e = TypingEngine(proxy: p, suggester: try suggester())
    e.resync()
    return (e, p)
  }

  /// Types `word` from time `t`, 200 ms a key but for the one at `pause`; the time of its last key.
  @discardableResult func type(_ word: String, pause: Int? = nil, from t: TimeInterval = 100, on e: TypingEngine) -> TimeInterval {
    var t = t
    for (n, k) in taps(word, Self.layout).enumerated() {
      t += n == pause ? 0.4 : 0.2
      e.character(String(k.character), at: k.point, landed: t)
    }
    return t
  }

  @Test func theEngineCountsTheTimeBetweenLandings() throws {
    let (e, p) = try engine()
    type("wuld", pause: 1, on: e)
    #expect(e.composing.map { $0.gap.map { ($0 * 10).rounded() } } == [nil, 4, 2, 2])
    #expect(e.pendingAutocorrection == "would")
    e.space()
    #expect(p.text == "I think the would ")
  }

  /// What came between two keys was no pause of the word's: a delete, shift, a held accent, a page of numbers.
  @Test func theTimeTakenBySomethingElseIsNoPause() throws {
    for between: (TypingEngine) -> Void in [
      { $0.character("x", landed: 100.3); $0.delete() },
      { $0.shiftTap(now: 100.3); $0.shiftTap(now: 101) },
      { $0.replaceLayout(with: Suggester(lexicons: $0.suggester.lexicons, layout: $0.suggester.layout)) },
    ] {
      let (e, _) = try engine()
      type("wu", on: e)
      between(e)
      type("ld", from: 101, on: e)
      #expect(e.composing.map { $0.gap == nil } == [true, false, true, false])
    }
    let (e, _) = try engine()
    e.character("c", landed: 100)
    e.character("é")
    e.character("d", landed: 101)
    #expect(e.composing.allSatisfy { $0.gap == nil })
  }
}
