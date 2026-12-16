import CoreGraphics
import Foundation
import Testing
@testable import V2TKeyboardCore

/// Times the keyboard's own work per key the way `KeyboardViewController` does it: the key through the engine,
/// then the bar (`suggestions()`, which also asks for the bold slot and the emoji) and the bold slot again, with
/// the emoji keywords loaded. Taps land around the key centres with a finger-like spread, so corrections run as
/// on a phone. Also times a swipe's decode. Mac timings: the phone's are in the keyboard debug log.
///
///     swift test -c release -Xswiftc -enable-testing --filter KeyLatencyBench 2>&1 | grep '^latency'
enum KeyLatencyBench {
  static func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }

  static func emojiIndex(_ lang: String) throws -> EmojiIndex {
    try EmojiIndex(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appending(path: "../../../../Keyboard/emoji-keywords-\(lang).txt").standardized)
  }

  struct Times {
    var key: [Double] = [], bar: [Double] = [], bold: [Double] = [], total: [Double] = []
    /// How many letters into its word each key was (0 for a space).
    var letters: [Int] = []
    /// What the bar and the bold slot held after each key, scores included: two builds that print the same
    /// fingerprint of it suggest the same words.
    var shown: [String] = []
  }

  /// A phone's own words (#191) after `sentences` were typed and kept.
  static func personal(_ sentences: [String]) -> PersonalLanguageModel {
    let model = PersonalLanguageModel()
    for s in sentences {
      var previous: String?
      for w in s.split(separator: " ").map({ $0.trimmingCharacters(in: .punctuationCharacters) }) where !w.isEmpty {
        model.record(word: w, previous: previous, sentenceStart: previous == nil)
        previous = w
      }
    }
    return model
  }

  /// Types each sentence, a key at a time, with taps scattered `spread` key widths around the key centres.
  static func type(_ sentences: [String], lexicons: [Lexicon], layout: KeyboardLayout, emoji: [String: EmojiIndex],
                   spread: Double, into t: inout Times, configure: (Suggester) -> Void = { _ in }) {
    var rng = SeededRandom(state: 7)
    let u = Double(layout.unitWidth)
    var centres: [Character: CGPoint] = [:]
    for k in layout.keys { if case .character(let c) = k.action, c.count == 1, let ch = c.first { centres[ch] = k.center } }
    // one engine for the whole run, as one keyboard session: its memos carry across words as on the phone
    let p = FakeProxy()
    let s = Suggester(lexicons: lexicons, layout: layout)
    configure(s)
    let e = TypingEngine(proxy: p, suggester: s)
    e.emojiIndexes = emoji
    var now = 0.0
    for sentence in sentences {
      p.text = ""
      e.resync()
      var letters = 0
      for ch in sentence {
        now += 0.2
        let c0 = ContinuousClock.now
        if ch == " " {
          e.space(now: now)
        } else {
          let point = centres[Character(ch.lowercased())].map {
            CGPoint(x: $0.x + CGFloat(rng.gaussian() * spread * u), y: $0.y + CGFloat(rng.gaussian() * spread * u))
          }
          e.character(String(ch), at: point, now: now)
        }
        let c1 = ContinuousClock.now
        let bar = e.suggestions()
        let c2 = ContinuousClock.now
        let bold = e.pendingAutocorrection
        let c3 = ContinuousClock.now
        letters = ch == " " ? 0 : letters + 1
        t.letters.append(letters)
        t.shown.append(bar.map { "\($0.word) \($0.kind) \($0.score)" }.joined(separator: ",") + "|" + (bold ?? ""))
        t.key.append(ms(c1 - c0))
        t.bar.append(ms(c2 - c1))
        t.bold.append(ms(c3 - c2))
        t.total.append(ms(c3 - c0))
      }
    }
  }

  static func stats(_ v: [Double]) -> String {
    let s = v.sorted()
    return String(format: "mean %.3f p50 %.3f p95 %.3f p99 %.3f max %.2f", s.reduce(0, +) / Double(s.count),
                  s[s.count / 2], s[s.count * 95 / 100], s[s.count * 99 / 100], s[s.count - 1])
  }
}

struct KeyLatencyBenchTests {
  @Test(.enabled(if: RealTypoEval.optimised, "timings mean nothing in a debug build: swift test -c release -Xswiftc -enable-testing --filter KeyLatencyBench"))
  func perKeyAndSwipe() throws {
    let en = try Fixtures.english.get(), es = try Fixtures.spanish.get()
    for lex in [en, es] {
      let made = ContinuousClock.now
      lex.prepare()  // as the keyboard does, off the main thread, when it opens
      print(String(format: "latency | %@ | table of common words %.1f ms", lex.language, KeyLatencyBench.ms(ContinuousClock.now - made)))
    }
    let emoji = ["en": try KeyLatencyBench.emojiIndex("en"), "es": try KeyLatencyBench.emojiIndex("es")]
    let layout = KeyboardLayout(width: 402, language: .english)
    let all = try RealTypoEval.sentences("en"), sentences = Array(all.prefix(400))
    let configure: (Suggester) -> Void = RealTypoTuning.spec.flatMap { RealTypoTuning.settings($0).first?.apply } ?? { _ in }
    // with the user's own words counted too, as on a phone: they are looked up for every word a key could mean
    // made afresh for each case, since typing the sentences adds to the counts
    let typed = Array(all.dropFirst(400).prefix(1200)), own = { KeyLatencyBench.personal(typed) }
    let stats = own().stats
    print("latency | own words \(stats.uniqueWords), pairs \(stats.uniquePairs)")
    for (name, lexicons, personal) in [("EN", [en], nil), ("EN+ES", [en, es], nil), ("EN+own", [en], own()), ("EN+ES+own", [en, es], own())] {
      var t = KeyLatencyBench.Times()
      KeyLatencyBench.type(sentences, lexicons: lexicons, layout: layout, emoji: emoji, spread: 0.25, into: &t) {
        configure($0)
        $0.personal = personal
      }
      for n in 1...6 {
        let v = zip(t.letters, t.bar).filter { $0.0 == n }.map(\.1)
        print("latency | \(name) | bar at letter \(n) \(KeyLatencyBench.stats(v)) ms")
      }
      print("bar-words | \(name) | \(t.shown.joined(separator: ";").hashValueStable)")
      print("latency | \(name) | key \(KeyLatencyBench.stats(t.key)) ms over \(t.key.count) keys")
      print("latency | \(name) | bar \(KeyLatencyBench.stats(t.bar)) ms")
      print("latency | \(name) | bold \(KeyLatencyBench.stats(t.bold)) ms")
      print("latency | \(name) | total \(KeyLatencyBench.stats(t.total)) ms")
    }
    // a swipe for each of the commonest words of three letters or more, on a finger-like trace
    let words = sentences.joined(separator: " ").lowercased().split { !$0.isLetter }.map(String.init).filter { $0.count >= 3 }
    var seen = Set<String>(), picked: [String] = []
    for w in words where seen.insert(w).inserted { picked.append(w); if picked.count == 300 { break } }
    for (name, lexicons) in [("EN", [en]), ("EN+ES", [en, es])] {
      let decoder = MultiSwipeDecoder(lexicons.map { SwipeDecoder(lexicon: $0, layout: layout) })
      var times: [Double] = [], decoded: [String] = []
      var rng = SeededRandom(state: 11)  // each set decodes the same traces
      for w in picked {
        guard let trace = syntheticTrace(w, layout: layout, jitter: 0.25, rng: &rng) else { continue }
        let c0 = ContinuousClock.now
        let got = decoder.decodeScored(trace, context: "I think ", limit: 4)
        times.append(KeyLatencyBench.ms(ContinuousClock.now - c0))
        decoded.append(got.map { "\($0.word) \($0.score)" }.joined(separator: ","))
      }
      print("latency | \(name) | swipe decode \(KeyLatencyBench.stats(times)) ms over \(times.count) swipes")
      print("swipe-words | \(name) | \(decoded.joined(separator: ";").hashValueStable)")
    }
    // the Spanish layout, whose ñ key has a letter that folds to n
    let esLayout = KeyboardLayout(width: 402, language: .spanish)
    let esWords = Array(Set(try RealTypoEval.sentences("es").joined(separator: " ").lowercased().split { !$0.isLetter }.map(String.init).filter { $0.count >= 3 })).sorted().prefix(400)
    for (name, lexicons) in [("ES", [es]), ("ES+EN", [es, en])] {
      let decoder = MultiSwipeDecoder(lexicons.map { SwipeDecoder(lexicon: $0, layout: esLayout) })
      var decoded: [String] = [], n = 0, ny = 0
      var rng = SeededRandom(state: 12)  // each set decodes the same traces
      for w in esWords {
        guard let trace = syntheticTrace(w, layout: esLayout, jitter: 0.25, rng: &rng) else { continue }
        let got = decoder.decodeScored(trace, context: "creo que ", limit: 4)
        decoded.append(got.map { "\($0.word) \($0.score)" }.joined(separator: ","))
        n += 1
        if w.contains("ñ") { ny += 1 }
      }
      print("swipe-words | \(name) | \(decoded.joined(separator: ";").hashValueStable) over \(n) swipes, \(ny) with ñ")
    }
  }
}

extension String {
  /// FNV-1a over the UTF-8 bytes: the same text gives the same number in every run, unlike `hashValue`.
  var hashValueStable: UInt64 { utf8.reduce(14695981039346656037) { ($0 ^ UInt64($1)) &* 1099511628211 } }
}
