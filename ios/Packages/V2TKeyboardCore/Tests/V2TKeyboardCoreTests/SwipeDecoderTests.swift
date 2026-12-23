import CoreGraphics
import Foundation
import Testing
@testable import V2TKeyboardCore

struct SwipeDecoderTests {
  /// The `n` commonest suggestible words of two or more letters, as typed (lowercase letters only).
  static func commonWords(_ lex: Lexicon, _ n: Int) -> [String] {
    var rows: [(String, Int)] = []
    for i in 0..<lex.count where lex.frequency(i) > 0 && lex.keyLength(i) >= 2 {
      let w = lex.word(i)
      if w == w.lowercased(), w.allSatisfy(\.isLetter) { rows.append((w, lex.frequency(i))) }
    }
    return rows.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.prefix(n).map(\.0)
  }

  struct Accuracy { var top1 = 0, top3 = 0, total = 0, misses: [String] = [], times: [Double] = [] }

  static func measure(_ lex: Lexicon, _ language: KeyboardLanguage, words n: Int, jitter: Double, seed: UInt64,
                      layout: KeyboardLayout? = nil) -> Accuracy {
    let layout = layout ?? KeyboardLayout(width: 402, language: language)
    let decoder = SwipeDecoder(lexicon: lex, layout: layout)
    var rng = SeededRandom(state: seed)
    var acc = Accuracy()
    for w in commonWords(lex, n) {
      acc.total += 1
      guard let trace = syntheticTrace(w, layout: layout, jitter: jitter, rng: &rng) else { acc.misses.append("\(w)->no trace"); continue }
      let t = ContinuousClock.now
      let got = decoder.decode(trace, limit: 3).map { $0.word.lowercased() }
      acc.times.append(Double((ContinuousClock.now - t).components.attoseconds) / 1e15)  // ms
      if got.first == w { acc.top1 += 1 } else if acc.misses.count < 25 { acc.misses.append("\(w)->\(got.first ?? "-")") }
      if got.contains(w) { acc.top3 += 1 }
    }
    return acc
  }

  @Test func changingLayoutReusesTheWordIndexButNotKeyPositions() throws {
    let lex = try Fixtures.lexicon("es")
    let phone = SwipeDecoder(lexicon: lex, layout: KeyboardLayout(width: 402))
    let pad = KeyboardLayout(width: 1024, language: .spanish, form: .padFull, landscape: true)
    let resized = SwipeDecoder(lexicon: lex, layout: pad)

    // Keep both buffers alive: rebuilding the same entries in the same order is still a full scan.
    let shared = phone.buckets.withUnsafeBufferPointer { a in
      resized.buckets.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
    }
    #expect(shared)
    var rng = SeededRandom(state: 2)
    // Avoid exact ties between neighbouring keys at a key centre.
    let trace = try #require(syntheticTrace("mañana", layout: pad, jitter: 0.25, rng: &rng))
    let fresh = SwipeDecoder(lexicon: try Fixtures.lexicon("es"), layout: pad)
    let expected = fresh.decode(trace)
    #expect(!expected.isEmpty)
    #expect(phone.decode(trace) != expected)
    #expect(resized.decode(trace) == expected)
  }

  @Test func cleanTracesDecodeToTheirWord() throws {
    let en = try Fixtures.english.get()
    let layout = KeyboardLayout(width: 402, language: .english)
    let decoder = SwipeDecoder(lexicon: en, layout: layout)
    var rng = SeededRandom(state: 1)
    for w in ["hello", "keyboard", "thanks", "tomorrow"] {
      let trace = try #require(syntheticTrace(w, layout: layout, jitter: 0, rng: &rng))
      #expect(decoder.decode(trace).first?.word == w)
    }
  }

  /// Known limit: with no sentence context the frequency prior can outrank a perfect trace of a rarer word.
  /// "dictation" (frequency 76) loses top place to "situation" but must stay in the suggestion bar.
  @Test func aPerfectTraceOfARarerWordStaysInTheSuggestionBar() throws {
    let layout = KeyboardLayout(width: 402, language: .english)
    let decoder = SwipeDecoder(lexicon: try Fixtures.english.get(), layout: layout)
    var rng = SeededRandom(state: 1)
    let trace = try #require(syntheticTrace("dictation", layout: layout, jitter: 0, rng: &rng))
    #expect(decoder.decode(trace, limit: 3).map(\.word).contains("dictation"))
  }

  @Test func spanishTracesThroughTheEnyeKeyDecodeToAccentedWords() throws {
    let es = try Fixtures.spanish.get()
    let layout = KeyboardLayout(width: 402, language: .spanish)
    let decoder = SwipeDecoder(lexicon: es, layout: layout)
    var rng = SeededRandom(state: 2)
    for w in ["mañana", "español", "niño", "también", "canción"] {
      let trace = try #require(syntheticTrace(w, layout: layout, jitter: 0, rng: &rng))
      #expect(decoder.decode(trace).first?.word == w)
    }
  }

  /// A swipe for "leaving" from a typing log (iPhone 17 Pro, English and Spanish on), as logged (48 of its 233
  /// points): it starts on l and ends by f. It was made while "E" was still being typed, the first letter of a
  /// mistyped "Eavin" left after deleting the rest, and the keyboard passed that letter as the word before.
  static let leaving: [CGPoint] = [
    (363, 82.3), (348, 86.7), (318, 77.7), (283.3, 57), (250.7, 38.3), (225, 29.7), (207.7, 28), (190, 24.3),
    (173.7, 20.3), (150.3, 14.7), (123.3, 12), (97, 15.3), (82, 25.7), (74, 35.3), (66.7, 44), (60.7, 52.3),
    (57.7, 60.3), (57.3, 67), (57.3, 73.3), (61, 84), (69.7, 98.7), (82, 116.7), (100.3, 135), (120.7, 146.7),
    (135.3, 148), (151, 140.3), (172.3, 115), (197.3, 88.7), (220.7, 72.3), (244.3, 59.3), (271.3, 41),
    (292.3, 23), (297, 15.3), (294, 15.7), (291, 20), (286.7, 32.7), (276.7, 65), (266.7, 96.3), (261.3, 117),
    (258.7, 125.3), (255.7, 127), (243.7, 127), (214.7, 114.3), (184.7, 95), (168.3, 80.7), (164.3, 72),
    (164.7, 69), (168, 69)
  ].map { CGPoint(x: $0.0, y: $0.1) }

  /// The keyboard as on the phone: English and Spanish on, an engine on an empty field, and a swipe decoder that reads
  /// the words before the swipe from the engine (`TypingEngine.context`), as KeyboardViewController does.
  static func keyboard() throws -> (engine: TypingEngine, decoder: MultiSwipeDecoder) {
    let layout = KeyboardLayout(width: 402, language: .english)
    let lexicons = [try Fixtures.english.get(), try Fixtures.spanish.get()]
    let e = TypingEngine(proxy: FakeProxy(), suggester: Suggester(lexicons: lexicons, layout: layout))
    e.resync()
    return (e, MultiSwipeDecoder(lexicons.map { SwipeDecoder(lexicon: $0, layout: layout) }))
  }

  /// "E" still being typed is not the word before the swipe: read as one, "e" (Spanish "and") made Spanish the
  /// likelier language, every English word paid the language prior's cap, and the Spanish "kirchhoff" won. Once a
  /// space has finished it, it is, but a single letter now moves the language by at most
  /// `LanguagePrior.shortWordCap`: weighed as any word, it makes "kirchhoff" again.
  @Test func lettersStillBeingTypedAreNotTheSwipesContext() throws {
    var (e, m) = try Self.keyboard()
    e.character("E")
    #expect(m.decodeScored(Self.leaving, context: e.context).first?.word == "leaving")
    e.space()
    #expect(m.decodeScored(Self.leaving, context: e.context).first?.word == "leaving")
    m.languagePrior.shortWordCap = .infinity
    #expect(m.decodeScored(Self.leaving, context: e.context).first?.word == "kirchhoff")
  }

  /// A swiped word has no space after it until the next word starts, and it is still the word before the next
  /// swipe: a Spanish one makes Spanish the likelier language for it (the same trace with no word before is
  /// "leaving").
  @Test func aSwipedWordIsTheNextSwipesContext() throws {
    let (e, m) = try Self.keyboard()
    #expect(m.decodeScored(Self.leaving, context: e.context).first?.word == "leaving")
    e.swipe(["pero"])
    #expect(m.decodeScored(Self.leaving, context: e.context).first?.word == "kirchhoff")
  }

  /// A word picked from the bar is finished: it is the word before the next swipe, where the letters it replaced
  /// were not.
  @Test func aWordPickedFromTheBarIsTheNextSwipesContext() throws {
    let (e, m) = try Self.keyboard()
    for ch in "per" { e.character(String(ch)) }
    #expect(m.decodeScored(Self.leaving, context: e.context).first?.word == "leaving")
    e.pick("pero")
    #expect(m.decodeScored(Self.leaving, context: e.context).first?.word == "kirchhoff")
  }

  /// A swipe for "speed" from a typing log (iPhone 17 Pro, English and Spanish on, #204), as logged (48 of its
  /// 130 points): it starts on s, goes to p, loops back across e, and lifts between d and f. Without checking that
  /// a candidate's interior keys were actually approached in order, the arc-length resample of "spread" shifted
  /// onto e and outranked "speed".
  static let speed: [CGPoint] = [
    (66.7, 70.7), (85, 70), (91.7, 70), (109.7, 69.7), (132.7, 68.3), (159.7, 66.3), (179.3, 64.3), (209.3, 60.3),
    (245.3, 54.7), (281.3, 46), (302, 40), (320.7, 35.3), (328, 35.3), (333, 35.3), (337.7, 35.3), (344.7, 35),
    (349.3, 31.7), (350, 26.7), (348.7, 23.3), (340.3, 17.7), (326.3, 12), (310, 7.7), (298, 4.7), (277.7, 1.3),
    (252.7, -1), (225, -1.7), (206, -1.7), (177, 1.7), (148.3, 11.3), (122, 24), (108.7, 31.3), (97.3, 38.3),
    (94.3, 42), (91.3, 46.7), (89.3, 49.3), (87.3, 54), (85.7, 57.3), (84, 61), (83.3, 63.3), (82.3, 68.7),
    (82.7, 76.3), (88, 84.3), (95, 89), (107.3, 94), (122, 95), (137.7, 95), (149, 93.3), (160.7, 88.7)
  ].map { CGPoint(x: $0.0, y: $0.1) }

  /// A swipe meant for "put" from the same typing log (#204), as logged (48 of its 63 points): it starts on p,
  /// passes across u, and lifts inside r (31.6 pt past t), so geometry alone rightly reads "poor".
  static let putOvershotToR: [CGPoint] = [
    (372.7, 21), (368.7, 21.7), (360.7, 22.7), (359.3, 22.7), (358, 23), (354.7, 24), (352.7, 24.3), (350.7, 25.3),
    (344.7, 27.7), (341, 28.7), (336.7, 30), (326.7, 32.3), (320.7, 33.3), (315, 34), (309, 35), (297, 35.7),
    (290.3, 35.7), (284.3, 35.7), (271.3, 35.7), (264.3, 35.7), (257.7, 35.7), (243.3, 35.7), (236.3, 36),
    (230, 36.3), (217.3, 36.7), (211.7, 36.7), (205.7, 37), (195, 37), (190, 37), (185.7, 37), (177.7, 37),
    (173.7, 37), (170.7, 37), (165.7, 37), (163.7, 37), (161.7, 37), (160.3, 37), (158.3, 37), (157.3, 37),
    (156.3, 37), (155, 37), (154.3, 37), (154, 37), (153.3, 37), (153, 37), (152.7, 37), (151, 38.3), (149.3, 40)
  ].map { CGPoint(x: $0.0, y: $0.1) }

  /// A swipe for "speed" after "it'll" must decode to "speed", not "spread" (#204).
  @Test func speedTraceDecodesToSpeedNotSpread() throws {
    let (_, m) = try Self.keyboard()
    let got = m.decodeScored(Self.speed, context: "Maybe it'll ")
    #expect(got.first?.word == "speed")
  }

  /// Known limit (#204): the trace lifts inside r (31.6 pt past t), so geometry reads "poor"; fixing it needs
  /// stronger follower context than Tatoeba's 0.38-nat lift on "didn't put".
  @Test func putTraceOvershotToRIsKnownLanguageModelLimit() throws {
    let (_, m) = try Self.keyboard()
    withKnownIssue("lifts inside r (31.6 pt past t); needs stronger follower bonus in a lexicon change (#204)") {
      #expect(m.decodeScored(Self.putOvershotToR, context: "They didn't ").first?.word == "put")
    }
  }

  @Test func aSingleTouchIsNotASwipe() throws {
    let decoder = SwipeDecoder(lexicon: try Fixtures.english.get(), layout: KeyboardLayout(width: 402))
    #expect(decoder.decode([CGPoint(x: 100, y: 30)]) == [])
  }

  /// Acceptance criterion 2: top-1 >= 90% and top-3 >= 97% on the 1,000 commonest words per language, with
  /// each key centre jittered by 0.25 key widths.
  @Test(arguments: [("en", KeyboardLanguage.english), ("es", KeyboardLanguage.spanish)])
  func noisyTracesOfCommonWordsMeetTheAccuracyTarget(lang: String, language: KeyboardLanguage) throws {
    let lex = try Fixtures.lexicon(lang)
    let acc = Self.measure(lex, language, words: 1000, jitter: 0.25, seed: 42)
    let p95 = acc.times.sorted()[Int(Double(acc.times.count) * 0.95)]
    print("swipe \(lang): top1 \(acc.top1)/\(acc.total) top3 \(acc.top3)/\(acc.total) p95 \(String(format: "%.1f", p95)) ms misses \(acc.misses)")
    #expect(Double(acc.top1) / Double(acc.total) >= 0.90)
    #expect(Double(acc.top3) / Double(acc.total) >= 0.97)
  }

  /// The same target on the iPad keyboards: 11-inch portrait and landscape, and the 13-inch full keyboard. Its keys are wider than tall, and
  /// the extra punctuation keys sit in the bottom letter row.
  @Test(arguments: [("en", KeyboardLanguage.english), ("es", KeyboardLanguage.spanish)])
  func noisyTracesMeetTheAccuracyTargetOnTheIPadKeyboard(lang: String, language: KeyboardLanguage) throws {
    let lex = try Fixtures.lexicon(lang)
    for (w, form, land) in [(CGFloat(834), KeyboardForm.pad, false), (1194, .pad, true), (1032, .padFull, false), (1376, .padFull, true)] {
      let layout = KeyboardLayout(width: w, language: language, form: form, landscape: land)
      let acc = Self.measure(lex, language, words: 1000, jitter: 0.25, seed: 42, layout: layout)
      print("swipe ipad \(form) \(lang) \(Int(w)): top1 \(acc.top1)/\(acc.total) top3 \(acc.top3)/\(acc.total)")
      #expect(Double(acc.top1) / Double(acc.total) >= 0.90)
      #expect(Double(acc.top3) / Double(acc.total) >= 0.97)
    }
  }
}

/// Replays the logged `swipe` traces in a keyboard debug log (#162, #204) with the rebuilt engine context.
///
///     V2T_KB_LOG=~/.v2t/eval/kb-logs/.../keyboard.jsonl swift test --filter SwipeLogReplay 2>&1 | grep '^swipe-replay'
struct SwipeLogReplay {
  struct Entry {
    let idx: Int
    let trace: [CGPoint]
    let logged: [String]
    let now: [String]
    let scores: [Double]
    var outcome: String
    var picked: String?

    /// Known target: kept swipes (with the #204 spread -> speed trace), replaced swipes (picked word),
    /// plus the #204 poor -> put trace.
    var target: String? {
      if trace == SwipeDecoderTests.speed { "speed" }
      else if trace == SwipeDecoderTests.putOvershotToR { "put" }
      else if outcome == "kept" { logged.first }
      else if outcome == "replaced" { picked }
      else { nil }
    }
  }

  struct Summary {
    let total: Int
    let matchedLogged: Int
    let kept: Int
    let replaced: Int
    let deleted: Int
    let known: Int
    let top1: Int
    let top4: Int
    let swipes: [Entry]
  }

  static func replay(lines: [String], lexicons: [String: Lexicon]) -> Summary {
    var engine: TypingEngine?, proxy = FakeProxy(), decoder: MultiSwipeDecoder?
    var total = 0, matchedLogged = 0
    var swipes: [Entry] = []
    var openIdx: Int?
    for (lineNo, line) in lines.enumerated() {
      guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
            let name = o["e"] as? String else { continue }
      let now = (o["t"] as? Double ?? 0) / 1000
      if name == "appear" {
        openIdx = nil
        guard (o["form"] as? String ?? "phone") == "phone" else { engine = nil; decoder = nil; continue }
        let langs = (o["languages"] as? [String] ?? ["en"]).compactMap { lexicons[$0] }
        let layout = KeyboardLayout(width: CGFloat(o["width"] as? Double ?? 402),
                                    language: KeyboardLanguage(rawValue: o["layout"] as? String ?? "en") ?? .english)
        proxy = FakeProxy()
        let e = TypingEngine(proxy: proxy, suggester: Suggester(lexicons: langs, layout: layout))
        engine = e
        decoder = MultiSwipeDecoder(langs.map { SwipeDecoder(lexicon: $0, layout: layout) })
        continue
      }
      guard let e = engine, let d = decoder else { continue }
      switch name {
      case "field":
        e.traits = FieldTraits(autocorrect: o["autocorrect"] as? Bool ?? true)
        e.resync()
        openIdx = nil
      case "key":
        guard let text = o["text"] as? String, o["search"] as? Bool != true else { continue }
        let p = (o["p"] as? [Double]).map { CGPoint(x: $0[0], y: $0[1]) }
        e.character(text, at: p, now: now)
        openIdx = nil
      case "act":
        if o["search"] as? Bool == true { break }
        switch o["a"] as? String {
        case "space": e.space(now: now); openIdx = nil
        case "returnKey": e.returnKey(); openIdx = nil
        case "tab": e.character("\t"); openIdx = nil
        case "delete":
          e.delete()
          if let oi = openIdx { swipes[oi].outcome = "deleted"; openIdx = nil }
        case "deleteWord":
          e.deleteWord()
          if let oi = openIdx { swipes[oi].outcome = "deleted"; openIdx = nil }
        case "shift": e.shiftTap(now: now)
        case "capsLock": e.capsLockTap()
        default: break
        }
      case "swipe":
        guard o["ignored"] == nil, o["applied"] as? Bool == true,
              let raw = o["trace"] as? [[Double]], raw.count >= 2 else { continue }
        let trace = raw.map { CGPoint(x: $0[0], y: $0[1]) }
        let logged = (o["candidates"] as? [[String: Any]] ?? []).compactMap { $0["w"] as? String }
        var d = d
        d.languagePrior = e.suggester.languagePrior
        let got = d.decodeScored(trace, context: e.context)
        let words = got.map(\.word)
        total += 1
        if words.first == logged.first { matchedLogged += 1 }
        swipes.append(Entry(idx: lineNo + 1, trace: trace, logged: logged, now: words, scores: got.map(\.score), outcome: "kept", picked: nil))
        openIdx = swipes.count - 1
        // keep context locked to what the phone actually committed
        if let first = logged.first { e.swipe([first] + Array(logged.dropFirst())) }
      case "pick":
        let bar = e.suggestions()
        let w = o["word"] as? String ?? (o["slot"] as? Int).flatMap { $0 >= 0 && $0 < bar.count ? bar[$0].word : nil }
        if let oi = openIdx, let w, swipes[oi].logged.contains(where: { $0.lowercased() == w.lowercased() }) {
          swipes[oi].outcome = "replaced"; swipes[oi].picked = w
        }
        openIdx = nil
        if let w { e.pick(w) }
      case "cursor":
        let by = o["by"] as? Int ?? 0
        if by < 0 { proxy.text = String(proxy.text.dropLast(-by)) }
        proxy.text += String(repeating: "█", count: max(1, by))
        e.resync()
        openIdx = nil
      case "emoji":
        if let s = o["emoji"] as? String { e.emoji(s) }
        openIdx = nil
      case "host", "dictation":
        let chars = o["chars"] as? Int ?? 0
        if name == "host" { proxy.text = "" } else { e.insertFinished("") }
        proxy.text += String(repeating: "█", count: chars)
        e.resync()
        openIdx = nil
      default: break
      }
    }
    var kept = 0, replaced = 0, deleted = 0, known = 0, top1 = 0, top4 = 0
    for s in swipes {
      switch s.outcome {
      case "kept": kept += 1
      case "replaced": replaced += 1
      case "deleted": deleted += 1
      default: break
      }
      if let target = s.target {
        known += 1
        if s.now.first?.lowercased() == target.lowercased() { top1 += 1 }
        if s.now.contains(where: { $0.lowercased() == target.lowercased() }) { top4 += 1 }
      }
    }
    return Summary(total: total, matchedLogged: matchedLogged, kept: kept, replaced: replaced,
                   deleted: deleted, known: known, top1: top1, top4: top4, swipes: swipes)
  }

  @Test func punctuationThenDeleteKeepsSwipedWord() throws {
    let layout = KeyboardLayout(width: 402, language: .english)
    var rng = SeededRandom(state: 1)
    let pts = try #require(syntheticTrace("hello", layout: layout, jitter: 0, rng: &rng))
    let trace = pts.map { "[\($0.x),\($0.y)]" }.joined(separator: ",")
    let lines = [
      #"{"e":"appear","t":0,"form":"phone","width":402,"layout":"en","languages":["en"]}"#,
      #"{"e":"swipe","t":100,"applied":true,"trace":[\#(trace)],"candidates":[{"w":"hello"},{"w":"help"}]}"#,
      #"{"e":"key","t":200,"text":","}"#,
      #"{"e":"act","t":300,"a":"delete"}"#,
    ]
    let summary = Self.replay(lines: lines, lexicons: ["en": try Fixtures.english.get()])
    #expect(summary.total == 1)
    #expect(summary.kept == 1)
    #expect(summary.deleted == 0)
    #expect(summary.known == 1)
    #expect(summary.swipes.first?.outcome == "kept")
  }

  @Test(.enabled(if: LogReplayEval.path != nil, "set V2T_KB_LOG=<path to keyboard.jsonl>"))
  func replayLoggedSwipes() throws {
    let path = try #require(LogReplayEval.path)
    let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
    let lexicons = ["en": try Fixtures.english.get(), "es": try Fixtures.spanish.get()]
    let summary = Self.replay(lines: lines, lexicons: lexicons)
    for s in summary.swipes where s.now.first != s.logged.first {
      let top = zip(s.now.prefix(4), s.scores.prefix(4)).map { "\($0.0)(\(String(format: "%.2f", $0.1)))" }.joined(separator: ",")
      print("swipe-replay | L\(s.idx) [\(s.outcome)] logged=\(s.logged.first ?? "-") target=\(s.target ?? "?") now=\(top)")
    }
    print("swipe-replay | summary total=\(summary.total) matchedLogged=\(summary.matchedLogged)/\(summary.total) kept=\(summary.kept) replaced=\(summary.replaced) deleted=\(summary.deleted) known=\(summary.known) top1=\(summary.top1)/\(summary.known) top4=\(summary.top4)/\(summary.known)")
  }
}

/// Tuning sweep, off by default: `V2T_TUNE=1 swift test -c release --filter SwipeTuning`.
struct SwipeTuning {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["V2T_TUNE"] != nil))
  func frequencyWeightSweep() throws {
    for lang in ["en", "es"] {
      let lex = try Fixtures.lexicon(lang)
      for (w, es) in [(5.0, 100.0), (5.0, 0.4), (5.0, 0.6), (5.0, 0.9), (7.5, 0.6), (3.0, 0.6)] {
        let layout = KeyboardLayout(width: 402, language: lang == "es" ? .spanish : .english)
        let d = SwipeDecoder(lexicon: lex, layout: layout)
        d.frequencyWeight = w
        d.endpointStd = es
        var rng = SeededRandom(state: 7)
        var t1 = 0, t3 = 0, n = 0, times: [Double] = []
        for word in SwipeDecoderTests.commonWords(lex, 600) {
          guard let tr = syntheticTrace(word, layout: layout, jitter: 0.25, rng: &rng) else { continue }
          let t = ContinuousClock.now
          let got = d.decode(tr, limit: 3).map { $0.word.lowercased() }
          times.append(Double((ContinuousClock.now - t).components.attoseconds) / 1e15)
          n += 1; if got.first == word { t1 += 1 }; if got.contains(word) { t3 += 1 }
        }
        times.sort()
        print("tune \(lang) w=\(w) es=\(es): top1 \(t1)/\(n) top3 \(t3)/\(n) p50 \(String(format: "%.1f", times[n / 2])) p95 \(String(format: "%.1f", times[n * 95 / 100])) ms")
      }
    }
  }
}

