import CoreGraphics
import Foundation
import Testing
@testable import V2TKeyboardCore

/// `decode` skips words whose key path cannot pass the length check or beat the last word kept. These pin that the
/// skipping changes nothing: the same words and scores as scoring every word in the trace's start and end buckets.
struct SwipeDecoderPruningTests {
  /// Every candidate in the buckets `decode` reads, scored, best first (ties in reading order, as `decode` keeps them).
  static func unpruned(_ d: SwipeDecoder, _ trace: [CGPoint], limit: Int, bonus: [Int: Double]) -> [SwipeDecoder.Candidate] {
    let q = SwipeDecoder.Query(trace)
    var all: [(word: String, score: Double, order: Int)] = []
    for s in d.nearestLetters(to: trace[0], 2) {
      for e in d.nearestLetters(to: trace[trace.count - 1], 2) {
        for id in d.buckets[Int(s - 97) * 26 + Int(e - 97)] {
          if let (w, sc) = d.score(Int(id), q, bonus: bonus) { all.append((w, sc, all.count)) }
        }
      }
    }
    let best = all.sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }.prefix(limit * 2)
    var seen = Set<String>()
    return Array(best.filter { seen.insert($0.word.lowercased()).inserted }.prefix(limit)).map { .init(word: $0.word, score: $0.score) }
  }

  static func check(_ lex: Lexicon, _ language: KeyboardLanguage, extra: [String], seed: UInt64,
                    tune: (SwipeDecoder) -> Void = { _ in }) throws -> Int {
    let layout = KeyboardLayout(width: 402, language: language)
    let d = SwipeDecoder(lexicon: lex, layout: layout)
    tune(d)
    var rng = SeededRandom(state: seed)
    var checked = 0
    for (n, w) in (SwipeDecoderTests.commonWords(lex, 150) + extra).enumerated() {
      for jitter in [0.0, 0.35] {
        let trace = try #require(syntheticTrace(w, layout: layout, jitter: jitter, rng: &rng), "no trace for \(w)")
        // every third trace with a context bonus on a few entries, as the bar's previous word gives
        let bonus: [Int: Double] = n % 3 == 0 ? Dictionary((0..<20).map { _ in (Int.random(in: 0..<lex.count, using: &rng), 2.5) }) { a, _ in a } : [:]
        #expect(d.decode(trace, limit: 5, bonus: bonus) == unpruned(d, trace, limit: 5, bonus: bonus), "\(w), jitter \(jitter)")
        checked += 1
      }
    }
    return checked
  }

  @Test func englishLayoutPrunesNothingThatWouldRank() throws {
    #expect(try Self.check(Fixtures.english.get(), .english, extra: ["keyboard", "dictation", "put", "speed"], seed: 11) > 300)
  }

  /// Case penalties tuned below zero (QualityTuning can) raise a name's or acronym's score: the bound allows for it.
  @Test func negativeCasePenaltiesPruneNothingThatWouldRank() throws {
    #expect(try Self.check(Fixtures.english.get(), .english, extra: ["us", "uk", "it", "am", "ok"], seed: 13) {
      $0.acronymPenalty = -10; $0.properNounPenalty = -3
    } > 300)
  }

  /// ñ has a key of its own on the Spanish layout but folds to n in the lexicon's keys, which is what foldDrift covers.
  @Test func spanishLayoutWithEnyePrunesNothingThatWouldRank() throws {
    #expect(try Self.check(Fixtures.spanish.get(), .spanish, extra: ["ñandú", "ñoño", "ñu", "mañana", "niño", "año", "señor", "compañía"], seed: 12) > 300)
  }
}
