import CoreGraphics
import Foundation
import Testing
@testable import V2TKeyboardCore

/// What the pause inside a word is worth to autocorrect (`Suggester.pauseCredit`), on public words typed with made-up
/// times. The times follow the summary figures of real typing logs (ios/AUTOCORRECT.md, "The pause where a letter is
/// missing"): each gap is a pace times a ratio drawn from the ordinary ones, and the gap where a letter is missing
/// or wrong from its own.
///
/// - Missing letters: words of five letters or more from RealTypoEval's Tatoeba sentences (taps at the key centres) and
///   from NoisyTypingEval's Enron sentences (real taps), one letter inside each left out.
/// - Right words: words the lists lack, with a pause in the middle, and whole sentences through the engine.
/// - Wrong letters: RealTypoEval's misspellings, and NoisyTypingEval's mistapped words.
///
/// The settings were picked on the first half of each set (Enron: the development split); the second is reported.
///
///     swift test -c release -Xswiftc -enable-testing --filter PauseEval 2>&1 | grep '^pause'
///
/// `V2T_WORD_LIST` names a file of right words, one a line; without it a Mac's /usr/share/dict/web2 is read.
enum PauseEval {
  /// Ratios to the word's median gap, as (share of gaps below, ratio) points of the measured distribution.
  typealias Spread = [(share: Double, ratio: Double)]
  static func deciles(_ v: [Double]) -> Spread { v.enumerated().map { (Double($0.offset) / 10, $0.element) } }
  static let ordinary: Spread = [(0, 0.23), (0.05, 0.48), (0.1, 0.58), (0.25, 0.79), (0.42, 1), (0.58, 1), (0.75, 1.18), (0.9, 1.43),
                                 (0.95, 1.7), (0.975, 2.07), (1, 7.49)]
  static let missing = deciles([0.53, 1.23, 1.39, 1.63, 1.72, 1.87, 1.96, 2.09, 2.28, 2.63, 3.43])
  static let wrong = deciles([0.29, 0.46, 0.8, 0.86, 0.94, 1.04, 1.19, 1.3, 1.65, 2.13, 2.86])
  static let pace = deciles([0.133, 0.17, 0.175, 0.182, 0.193, 0.21, 0.215, 0.23, 0.258, 0.277, 0.425])

  static func draw(_ s: Spread, _ rng: inout SeededRandom) -> Double {
    let u = Double.random(in: 0..<1, using: &rng), i = max(1, s.firstIndex { $0.share > u } ?? s.count - 1), a = s[i - 1], b = s[i]
    return a.ratio + (b.ratio - a.ratio) * (u - a.share) / (b.share - a.share)
  }

  /// One word as typed, and what it should be.
  struct Item: Sendable {
    let typed: [TypedKey], want: Set<String>, context: TypingContext, firstHalf: Bool
  }

  /// `letters` with gaps, the one before touch `at` drawn from `spread`.
  static func timed(_ letters: [(Character, CGPoint?)], at: Int?, from spread: Spread, _ rng: inout SeededRandom) -> [TypedKey] {
    let pace = draw(Self.pace, &rng)
    return letters.enumerated().map { n, l in
      TypedKey(l.0, at: l.1, gap: n == 0 ? nil : pace * draw(n == at ? spread : ordinary, &rng))
    }
  }

  static func centres(_ word: String, _ layout: KeyboardLayout) -> [(Character, CGPoint?)] {
    RealTypoEval.taps(word, layout).map { ($0.character, $0.point) }
  }

  static func plain(_ w: String) -> Bool { w.allSatisfy { $0.isASCII && $0.isLetter } }

  /// Up to `n` of them, the same ones every time.
  static func some(_ items: [Item], _ n: Int = 20000) -> [Item] {
    var rng = SeededRandom(state: 5)
    return items.count <= n ? items : Array(items.shuffled(using: &rng).prefix(n))
  }

  /// Sentence words with one letter inside left out, where the pause falls.
  static func missingLetters(_ sentences: [String], _ layout: KeyboardLayout, draws: Int) -> [Item] {
    var rng = SeededRandom(state: 1), out: [Item] = []
    for _ in 0..<draws {
      for (i, s) in sentences.enumerated() {
        for span in RealTypoEval.sentenceWordSpans(s) where span.word.count >= 5 && plain(span.word) {
          var l = centres(span.word, layout)
          let at = Int.random(in: 1..<l.count - 1, using: &rng)
          l.remove(at: at)
          out.append(Item(typed: timed(l, at: at, from: missing, &rng), want: [span.word.lowercased()], context: TypingContext(before: span.before),
                          firstHalf: i % 2 == 0))
        }
      }
    }
    return out
  }

  /// Every Enron word with a tap a letter, with its taps on v2t's layout.
  static func enron(_ layout: KeyboardLayout, _ body: (_ word: String, _ taps: [(Character, CGPoint?)], _ context: TypingContext, _ dev: Bool) -> Void) throws {
    let keyboards = try NoisyTyping.keyboards(try NoisyTyping.file("keyboards.txt"))
    for split in ["dev", "test"] {
      for s in try NoisyTyping.sentences(try NoisyTyping.file("\(split).txt")) {
        guard let keys = keyboards[s.keyboard] else { continue }
        let map = NoisyTyping.Mapping(from: keys, to: layout)
        for (i, (word, taps)) in zip(s.words, s.taps).enumerated() where taps.count == word.count {
          body(word, taps.map { (NoisyTyping.letter(at: map($0.down), in: layout).letter, map($0.up)) },
               TypingContext(before: s.words[..<i].map { $0 + " " }.joined()), split == "dev")
        }
      }
    }
  }

  /// Words that are right and in none of `lists`, with a pause before a letter in the middle (`paused`) or at an even pace.
  static func unlisted(_ words: [String], lists: [Lexicon], _ layout: KeyboardLayout, before: String, paused: Bool) -> [Item] {
    var rng = SeededRandom(state: 2)
    let s = Suggester(lexicons: lists, layout: layout)
    return words.enumerated().filter { $0.element.count >= 4 && plain($0.element) && !s.isWord($0.element) }.map { i, w in
      let l = centres(w, layout), at = paused ? Int.random(in: 1..<l.count, using: &rng) : nil
      return Item(typed: timed(l, at: at, from: missing, &rng), want: [w.lowercased()], context: TypingContext(before: before), firstHalf: i % 2 == 0)
    }
  }

  /// RealTypoEval's misspellings, the wrong letter's pause where they part from the word meant.
  static func misspelt(_ rows: [(String, [String])], _ layout: KeyboardLayout, before: String) -> [Item] {
    var rng = SeededRandom(state: 3)
    return rows.enumerated().filter { $0.element.0.count >= 2 }.map { i, row in
      let at = zip(row.0, row.1[0]).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? row.0.count - 1
      return Item(typed: timed(centres(row.0, layout), at: at, from: wrong, &rng), want: Set(row.1.map { $0.lowercased() }),
                  context: TypingContext(before: before), firstHalf: i % 2 == 0)
    }
  }

  /// Sentence words with another slip than a missing or wrong letter: two neighbours swapped, or a tap too many on a key
  /// beside the one meant. No pause belongs to it.
  static func otherSlips(_ sentences: [String], _ layout: KeyboardLayout) -> [Item] {
    var rng = SeededRandom(state: 6), out: [Item] = []
    let keys = layout.keys.filter { $0.label.count == 1 && plain($0.label) }
    for (i, s) in sentences.enumerated() {
      for span in RealTypoEval.sentenceWordSpans(s) where span.word.count >= 5 && plain(span.word) {
        var l = centres(span.word, layout)
        let at = Int.random(in: 1..<l.count - 1, using: &rng)
        if Bool.random(using: &rng) { l.swapAt(at, at + 1) } else {
          let c = l[at].1!, near = keys.filter { $0.center != c && hypot($0.center.x - c.x, $0.center.y - c.y) < 1.3 * layout.unitWidth }
          let k = near.randomElement(using: &rng)!
          l.insert((Character(k.label.lowercased()), k.center), at: at + 1)
        }
        out.append(Item(typed: timed(l, at: nil, from: ordinary, &rng), want: [span.word.lowercased()], context: TypingContext(before: span.before),
                        firstHalf: i % 2 == 0))
      }
    }
    return out
  }

  struct Counts: Sendable {
    var n = 0, right = 0, other = 0, left = 0
    /// Against the same words with the pause ignored: right now and not before, right before and not now, and changed
    /// where the letters were left.
    var gained = 0, lost = 0, newlyChanged = 0
  }

  typealias Setting = (name: String, apply: @Sendable (Suggester) -> Void)

  /// Each item's word after autocorrect under each of `settings`, against the rule turned off. Left out: letters that are
  /// a word of the lists, since autocorrect never comes to the pause for them, and slips on a word the lists lack.
  static func counts(_ items: [Item], lists: [Lexicon], layout: KeyboardLayout, settings: [Setting]) async -> [Counts] {
    await withTaskGroup(of: [Counts].self) { group in
      for start in stride(from: 0, to: items.count, by: 200) {
        let some = Array(items[start..<min(start + 200, items.count)])
        group.addTask { counted(some, Suggester(lexicons: lists, layout: layout), settings) }
      }
      var all = [Counts](repeating: Counts(), count: settings.count)
      for await part in group {
        for (i, c) in part.enumerated() {
          all[i].n += c.n; all[i].right += c.right; all[i].other += c.other; all[i].left += c.left
          all[i].gained += c.gained; all[i].lost += c.lost; all[i].newlyChanged += c.newlyChanged
        }
      }
      return all
    }
  }

  private static func counted(_ items: [Item], _ s: Suggester, _ settings: [Setting]) -> [Counts] {
    var out = [Counts](repeating: Counts(), count: settings.count)
    let shipped = (ratio: s.pauseRatio, credit: s.pauseCredit)
    for item in items {
      let literal = String(item.typed.map(\.character))
      guard !s.isWord(literal), item.want.contains(literal.lowercased()) || item.want.contains(where: { w in s.lexicons.contains { $0.entry(of: w) != nil } }) else { continue }
      s.pauseCredit = 0
      let before = s.autocorrection(for: item.typed, context: item.context)
      let was = item.want.contains((before ?? literal).lowercased())
      for (i, setting) in settings.enumerated() {
        (s.pauseRatio, s.pauseCredit) = shipped
        setting.apply(s)
        let got = s.autocorrection(for: item.typed, context: item.context)
        let now = item.want.contains((got ?? literal).lowercased())
        out[i].n += 1
        if now { out[i].right += 1 } else if got == nil { out[i].left += 1 } else { out[i].other += 1 }
        if now, !was { out[i].gained += 1 }
        if was, !now { out[i].lost += 1 }
        if before == nil, got != nil { out[i].newlyChanged += 1 }
      }
    }
    return out
  }

  /// Whole sentences through the engine with landing times, a pause in the middle of every word of four letters or more
  /// when `paused`: how many words autocorrect changed.
  static func changedWords(_ sentences: [String], lists: [Lexicon], layout: KeyboardLayout, paused: Bool, _ setting: (Suggester) -> Void) -> (words: Int, changed: Int, text: [String]) {
    var rng = SeededRandom(state: 4), words = 0, changed = 0, text: [String] = []
    for sentence in sentences {
      let p = FakeProxy(), s = Suggester(lexicons: lists, layout: layout)
      setting(s)
      let e = TypingEngine(proxy: p, suggester: s)
      e.resync()
      var t = 100.0
      for (i, word) in sentence.split(separator: " ").enumerated() {
        if i > 0 { t += 0.2; e.space(now: t) }
        let at = paused && word.count >= 4 ? Int.random(in: 2..<word.count, using: &rng) : nil
        for (n, key) in timed(centres(String(word), layout), at: at, from: missing, &rng).enumerated() {
          t += n == 0 ? 0.2 : key.gap!
          e.character(String(key.character), at: key.point, landed: t, now: t)
        }
      }
      e.space(now: t + 1)
      let want = sentence.split(separator: " "), got = p.text.split(separator: " ")
      words += want.count
      changed += zip(want, got).filter { $0 != $1 }.count + abs(want.count - got.count)
      text.append(p.text)
    }
    return (words, changed, text)
  }
}

struct PauseEvalTests {
  static let on: [PauseEval.Setting] = [("ignored", { $0.pauseCredit = 0 }), ("used", { _ in })]

  func row(_ name: String, _ items: [PauseEval.Item], lists: [Lexicon], layout: KeyboardLayout) async -> PauseEval.Counts {
    var last = PauseEval.Counts()
    for half in [true, false] {
      let some = PauseEval.some(items.filter { $0.firstHalf == half })
      for (setting, c) in zip(Self.on, await PauseEval.counts(some, lists: lists, layout: layout, settings: Self.on)) {
        print("pause | \(name) | \(half ? "tuning" : "reported") | pause \(setting.name) | \(c.n) | \(RealTypoEval.pct(c.right, c.n)) | \(RealTypoEval.pct(c.other, c.n)) | \(RealTypoEval.pct(c.left, c.n)) | \(c.gained) | \(c.lost) | \(c.newlyChanged)")
        #expect(c.newlyChanged == 0, "\(name): the pause changed letters autocorrect leaves")
        last = c
      }
    }
    return last
  }

  @Test(.enabled(if: RealTypoEval.optimised, "slow in a debug build: run swift test -c release -Xswiftc -enable-testing --filter PauseEval"))
  func thePauseRepairsMissingLettersAndBreaksNoRightWord() async throws {
    let en = try Fixtures.english.get(), es = try Fixtures.spanish.get()
    let enLayout = KeyboardLayout(width: 402, language: .english), esLayout = KeyboardLayout(width: 402, language: .spanish)
    let enText = try RealTypoEval.sentences("en"), esText = try RealTypoEval.sentences("es")
    print("pause | set | half | setting | words | right | another word | left as typed | repaired by the pause | lost to it | left before and changed now")
    var missing = [await row("missing letter, EN", PauseEval.missingLetters(enText, enLayout, draws: 5), lists: [en], layout: enLayout),
                   await row("missing letter, ES", PauseEval.missingLetters(esText, esLayout, draws: 5), lists: [es], layout: esLayout)]
    var slips = [await row("misspellings, EN", PauseEval.misspelt(try RealTypoEval.misspellings("en"), enLayout, before: "xyzzy "), lists: [en], layout: enLayout),
                 await row("misspellings, ES", PauseEval.misspelt(try RealTypoEval.misspellings("es"), esLayout, before: "xyzzy "), lists: [es], layout: esLayout),
                 await row("swapped or extra letter, EN", PauseEval.otherSlips(enText, enLayout), lists: [en], layout: enLayout),
                 await row("swapped or extra letter, ES", PauseEval.otherSlips(esText, esLayout), lists: [es], layout: esLayout)]
    if NoisyTyping.available {
      var left: [PauseEval.Item] = [], mistapped: [PauseEval.Item] = [], rng = SeededRandom(state: 9)
      try PauseEval.enron(enLayout) { word, taps, context, dev in
        let letters = String(taps.map(\.0))
        if letters != word {
          let at = zip(word, letters).enumerated().first { $0.element.0 != $0.element.1 }?.offset
          mistapped.append(.init(typed: PauseEval.timed(taps, at: at, from: PauseEval.wrong, &rng), want: [word], context: context, firstHalf: dev))
        } else if word.count >= 5 {
          var l = taps
          let at = Int.random(in: 1..<l.count - 1, using: &rng)
          l.remove(at: at)
          left.append(.init(typed: PauseEval.timed(l, at: at, from: PauseEval.missing, &rng), want: [word], context: context, firstHalf: dev))
        }
      }
      missing.append(await row("missing letter, Enron taps", left, lists: [en], layout: enLayout))
      slips.append(await row("mistapped, Enron taps", mistapped, lists: [en], layout: enLayout))
    }
    for c in missing { #expect(c.gained > 10 * c.lost && Double(c.gained) >= 0.015 * Double(c.n), "missing letters repaired") }
    for c in slips { #expect(Double(c.lost - c.gained) <= 0.002 * Double(c.n), "other slips keep their fixes") }

    // right words: a dictionary's that the lists lack, Spanish with only English on, and whole sentences
    let list = ProcessInfo.processInfo.environment["V2T_WORD_LIST"].map { URL(fileURLWithPath: $0) } ?? MissingSpaceEval.web2
    if let words = try? String(contentsOf: list, encoding: .utf8).split(separator: "\n").map(String.init) {
      for paused in [true, false] {
        _ = await row("right words the lists lack, \(paused ? "a pause" : "even")", PauseEval.unlisted(words, lists: [en, es], enLayout, before: "I think the ", paused: paused),
                      lists: [en, es], layout: enLayout)
      }
    }
    let spanish = Set(esText.flatMap { RealTypoEval.sentenceWordSpans($0).map(\.word) }).sorted()
    _ = await row("Spanish words with only English on, a pause", PauseEval.unlisted(spanish, lists: [en], enLayout, before: "I think ", paused: true), lists: [en], layout: enLayout)
    for (name, text, lists, layout) in [("EN", enText, [en], enLayout), ("ES", esText, [es], esLayout), ("EN, EN+ES on", enText, [en, es], enLayout)] {
      for paused in [true, false] {
        let off = PauseEval.changedWords(text, lists: lists, layout: layout, paused: paused) { $0.pauseCredit = 0 }
        let on = PauseEval.changedWords(text, lists: lists, layout: layout, paused: paused) { _ in }
        print("pause | sentences \(name), \(paused ? "a pause in every word" : "even") | words \(on.words) | changed with the pause ignored \(off.changed) | used \(on.changed)")
        #expect(on.changed <= off.changed, "\(name): right words changed")
      }
    }
  }
}
