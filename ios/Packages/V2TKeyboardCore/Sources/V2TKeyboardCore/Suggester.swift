import CoreGraphics
import Foundation

/// One key press of the word being typed: the character the key produced and where the finger landed
/// (nil when it came from a long-press alternative or was read back from the document).
public struct TypedKey: Equatable, Sendable {
  public let character: Character
  public let point: CGPoint?
  /// Seconds from the landing of the word's previous key to this one's; nil when that is not known (the first key,
  /// one typed after a delete, text read back from the document, a key with no finger).
  public let gap: TimeInterval?
  public init(_ character: Character, at point: CGPoint? = nil, gap: TimeInterval? = nil) {
    self.character = character
    self.point = point
    self.gap = gap
  }
}

public struct Suggestion: Equatable, Sendable {
  public enum Kind: Sendable { case typed, correction, completion, prediction, emoji }
  public let word: String
  public let kind: Kind
  public let score: Double
}

/// Spelling correction and completion for the word being typed.
///
/// A beam search walks the lexicons' sorted keys one typed letter at a time. Each touch can stand for the
/// key it hit or a neighbour, scored by a Gaussian over the distance from the touch to that key's centre;
/// an extra letter (a skipped touch) or a missed one (an inserted letter) costs a fixed penalty. Finished
/// words and completions then add a frequency prior. This is how a touch keyboard's spatial model works in
/// general; the constants are ours, tuned on tests/fixtures, not Apple's.
public final class Suggester: @unchecked Sendable {
  public var lexicons: [Lexicon]
  public let layout: KeyboardLayout
  /// Touch spread in key widths. NoisyTypingEval's real phone taps want it wider: on its test split 0.5 fixed 73.0%
  /// of the mistapped words against 70.9% at 0.42 (72.0% and 71.3% on full-size keyboards), with fewer wrong words.
  /// (Measured before `runnerUpLead`; with it the 0.42 row is 69.4%.)
  /// It stays at 0.42 because the taps at key centres want it narrow: 0.46 already made 31 more English and 23
  /// more Spanish wrong words on RealTypoEval's misspellings, and QualityEval's bar lost words after two and three
  /// letters. The neighbour floor (0 to 1) moved no development row by more than 0.4 points; a cutoff of 2.2 or 2.6
  /// key widths matched 1.8, and 1.4 fixed 2.3 points fewer.
  public var touchStd: Double = 0.42
  /// The least a neighbour of the key hit costs, however close the touch was to it.
  public var neighbourFloor: Double = 0.3
  /// Keys further than this from the touch, in key widths, are not offered for it.
  public var neighbourCutoff: Double = 1.8
  public var editPenalty: Double = 5.0
  public var frequencyWeight: Double = 8.0
  /// Per letter a completion adds beyond what was typed.
  public var completionPenalty: Double = 0.4
  /// Letters typed before the commonest longer words are offered as completions.
  public var minCompletionPrefix = 2
  public var beamWidth = 48
  public var maxEdits = 2
  /// A letter typed in place of another that is not next to it on the keyboard: a spelling slip
  /// ("absorbtion", "accomadation") rather than a touch that landed off its key. Infinity turns it off.
  /// Tuned on RealTypoEval's Wikipedia misspellings (RealTypoTuning): off fixed 83.6% of the English ones
  /// and 89.0% of the Spanish; 5 to 8 all fixed 87 to 90% and 91%; 4 and below, or 10, lost the gain.
  public var substitutionPenalty: Double = 7
  /// The same between two vowels, the commonest slip ("seperate", "definate"): 5 beat 7 by 1.5 points on
  /// the English misspellings and matched it on the Spanish.
  public var vowelSubstitutionPenalty: Double = 5
  /// Typed in lowercase, a capitalised entry (a name: "Ford" for "doed") is less likely meant.
  public var properNounPenalty: Double = 2.0
  /// Nats a correction must beat the word as typed by before autocorrect applies it.
  public var autocorrectMargin: Double = 2.0
  /// An all-capitals entry (an acronym) typed in lowercase, on top of `properNounPenalty`.
  public var acronymPenalty: Double = 2
  public var languagePrior = LanguagePrior()
  /// Nats per nat of bigram lift, as MultiSwipeDecoder's.
  public var bigramWeight: Double = 1
  /// Skipping a word's first touch ("hvent" read as "vent") or reading it as a letter that is not next to it
  /// ("fnd" as "and"), on top of the usual cost: the first letter is the one a typist most reliably means. 0
  /// treats it as any other touch. On RealTypoEval's misspellings, with the three weights below, 2 fixed 13 more
  /// English and 3 more Spanish ones than 0 and made 14 and 13 fewer wrong words; 3 did no better.
  public var firstTouchPenalty: Double = 2
  /// A last letter left off ("som" for "some", "agre" for "agree") as a correction autocorrect may apply, at this
  /// cost (half for a doubled letter, as inside a word). Infinity leaves such words to the bar's completions.
  /// At 5, `editPenalty`'s value, RealTypoEval fixed 35 more English and 51 more Spanish misspellings than
  /// without it and made 20 and 18 fewer wrong words; 4 and 7 did no better.
  public var lastLetterPenalty: Double = 5
  /// The lowest score a correction of something that is not a word may have and still be applied: below it the
  /// letters stay as typed rather than become an unlikely word. -infinity applies the best correction whatever
  /// it scores. On RealTypoEval -18 left 12 English and 43 Spanish misspellings unfixed that -infinity fixed, and
  /// kept 44 and 97 from becoming a wrong word; -16 gave up 28 and 127 fixes for 62 and 194, -20 only 4 and 6
  /// for 31 and 59.
  public var correctionFloor: Double = -18
  /// Nats by which a commoner word that goes on past the letters typed ("th": the, this) must beat the best
  /// correction ("to") for the letters to count as a word not yet finished: autocorrect then leaves them, and the
  /// bar keeps its completions. Infinity never leaves a correction for a completion. At 1, with the three weights
  /// above, RealTypoEval fixed 89.5% of the English misspellings and 90.9% of the Spanish (89.6% and 91.1% before
  /// any of them) and made a wrong word of 6.2% and 6.7% (8.9% and 8.2%); 0 gave up another point of fixes, and
  /// from 2 up QualityEval's bar lost the meant word after two letters.
  public var completionLead: Double = 1
  /// The nats the best correction must beat the next different word by; closer than that and the letters stay
  /// as typed, since either word may be the one meant ("ica" in a typing log became "ova", 0.1 ahead of "ice",
  /// where "I can" was meant). 0 turns the rule off. On RealTypoEval each step gives up about one fix for one
  /// wrong word avoided: 0.25 lost 33 English and 116 Spanish fixes and avoided 40 and 172 wrong words, 0.5
  /// lost 72 and 224 for 72 and 328, 0.75 lost 115 and 348 for 95 and 428, 1 lost 157 and 487 for 121 and 534.
  /// At 0.5 the two typing logs keep every correction that was right ("fnd" -> "find", "som" -> "some");
  /// 0.75 leaves those two as typed.
  public var runnerUpLead: Double = 0.5
  /// How many times in a row a letter is typed before it counts as stretched on purpose ("saaame", "nooo",
  /// "yesss"). Letters with such a run stay as typed, except one tap too many on a double letter ("boook" ->
  /// "book", "cannnot" -> "cannot"), and a run one longer is never corrected. `Int.max` turns the rule off.
  /// RealTypoEval has 15 English and 4 Spanish misspellings with a run of three, none longer; all but two
  /// ("asssassans", "resssurecting") are the extra tap. Without the rule "saaame" became "salaam", "soooo"
  /// "soon" and "yessss" "yeasts".
  public var stretchedRun = 3
  /// A space left out between two words ("needsme", "Weneed"): letters that are two words of one list, the
  /// second among the words that most often follow the first (the next-word statistics), become the two words
  /// when they score above the best correction. The pair scores as the first word would as a correction typed
  /// exactly, plus ln P(second | first), less this many nats. Infinity turns the rule off. With one space taken
  /// out of NoisyTypingEval's Enron sentences (MissingSpaceEval), 3 puts back 41.9% of the pairs and makes a
  /// wrong word of 19.2% (none and 41.0% without the rule); 5 and 7 put back 37.3% and 28.6%. On RealTypoEval 3
  /// costs 1 Spanish fix for 1 more wrong word, 0 costs 1 English and 4 Spanish fixes for 1 and 5.
  public var missingSpacePenalty: Double = 3
  /// Letters that are two words of one list, each three letters or more, that `missingSpacePenalty` does not
  /// take as a pair and whose best correction scores under this, are a compound the list lacks rather than a
  /// slip ("changelog": change, log; its correction "changeling" scored -15.0): autocorrect leaves them as typed
  /// instead of making a third word of them. -infinity turns the rule off. Of the 36,886 words of Webster's
  /// Second the English list lacks that are two English words (MissingSpaceEval), -14 makes another word of
  /// 10.5% (25.5% without the rule). On RealTypoEval -14 gives up 5 English and 12 Spanish fixes for 1 and 11
  /// fewer wrong words, -12 13 and 36 for 3 and 20, and -16 0 and 4 for 1 and 3 but leaves "changelog" (-15.0)
  /// to become "changeling". Leaving every such word as typed, whatever its correction scored, lost 6.3 points
  /// of English fixes and 6.2 of Spanish.
  public var compoundFloor: Double = -14
  /// When the language being written knows no words that follow the previous one, another language's do not
  /// count either (in the bar's next words, or as a bonus to its completions) unless that language is within this
  /// many nats of it (`followerLanguages`): after "Can u" the words that follow Spanish "u" (otros, otra) are
  /// not offered in an English sentence. Infinity lets every language's count as before. 0, 1 and infinity
  /// move no row of QualityEval or LanguageEval (RealTypoEval's Tatoeba sentences and the Enron ones, 34,000 next
  /// words and first letters); 0 keeps the bar English after "I'd le", where Spanish is 0.47 behind.
  public var followerLanguageGap: Double = 0
  /// A real word typed with one touch near the edge of its key ("Gappy" with the G touched by the H): the word
  /// the neighbouring key makes replaces it when that neighbour cost no more than `ambiguousTapCost` nats and the
  /// word, with the words before it, scores `ambiguousTapGap` nats above the one typed. A cost of -infinity turns
  /// the rule off. On NoisyTypingEval's development split 1 and 2 fix 172 more mistapped words (74.2% to 77.1%)
  /// for 14 more wrong words and 1 more word tapped right changed; on the test split 478 more (69.4% to 71.8%)
  /// for 36 (7.6% to 7.8%). A cost of 0.5 with a gap of 4 fixed 48 more for 6; 2 and 2, 208 for 17; a gap of 0
  /// changed 31 words tapped right. RealTypoEval does not move: at a key's centre no neighbour costs under 3
  /// nats.
  public var ambiguousTapCost: Double = 1
  public var ambiguousTapGap: Double = 2
  /// A pause this many times the word's median gap is where a letter may be missing (`longPauses`).
  public var pauseRatio: Double = 1.3
  /// When autocorrect is about to change the letters, the best word with a letter missing where the typist paused takes
  /// the place of its choice if it scores less than this many nats below it. Letters it would leave it still leaves, so
  /// no right word is newly changed. Taken off the cost of a missing letter instead, 2 newly changed 93 of 12,000 right
  /// words the lists lack, and 0.25 still 8. With `pauseRatio`, the setting that repaired the most on PauseEval's tuning
  /// half while no set of other slips lost more than 1 fix in 2,000 (ios/AUTOCORRECT.md). 0 turns the rule off.
  public var pauseCredit: Double = 2
  /// Weight on a version 3 lexicon's anchored signed bigram PMI (`min(contextCap, max(0, pmi - backoff))`, 0 for
  /// unseen pairs). Non-negative so `correctionFloor` and out-of-corpus words keep their baseline floor. Set to 0
  /// to fall back to the legacy top-24 `bigramWeight` lift.
  public var contextWeight: Double = 0.5
  public var contextCap: Double = 6
  /// Optional on-device personal counts (#191). Nil leaves every score identical to the built-in word lists.
  public var personal: PersonalLanguageModel?
  /// Maximum Bayesian weight on personal unigram counts (ramps up over `personalUnigramWarmup` recorded words).
  public var personalUnigramWeight: Double = 0.35
  public var personalUnigramWarmup: Double = 50
  public var personalUnigramCap: Double = 3.5
  /// Dirichlet pseudo-count on the built-in next-word distribution when blending personal bigram counts.
  /// Built-in top followers sit around P ≈ 0.05–0.12; at 25, a single one-off pair (count 1) will not displace
  /// strong built-in predictions (25 * 0.08 = 2.0), whereas a repeated personal phrase (2–3+ times) rises to the top.
  public var personalBigramPrior: Double = 25.0
  /// Weight and cap (in nats) on personal bigram conditional-probability lift for completions and autocorrect context.
  public var personalContextWeight: Double = 1.0
  public var personalContextCap: Double = 3.0

  private let centers: [CGPoint?]
  private let memoLock = NSLock()
  /// The beams of the last word searched, `beams[n]` before its nth letter: the next key carries the search on
  /// from where the last one stopped, and a delete steps back, rather than each key searching the word from
  /// its first letter (the bar took 17 to 23 ms a key ten letters into a word on an iPhone 17 Pro).
  private var searchMemo: (keys: [TypedKey], beams: [[State]], tuning: [Double], lexicons: [ObjectIdentifier], personalLexID: ObjectIdentifier?, personalKnownVersion: UInt64)?
  /// The last word ranked: the bar, the bold slot and the emoji lookup all ask about the same letters after a key.
  private var rankMemo: (keys: [TypedKey], context: TypingContext, tuning: [Double], lexicons: [ObjectIdentifier], personalID: ObjectIdentifier?, personalVersion: UInt64, ranking: Ranking)?

  public init(lexicons: [Lexicon], layout: KeyboardLayout) {
    self.lexicons = lexicons
    self.layout = layout
    self.centers = layout.letterCenters
  }

  struct State {
    var lex: Int
    var range: Range<Int>
    var prefix: [UInt8]
    var cost: Double
    var edits: Int
    /// The touches a letter was missed before, a bit each.
    var missed: UInt64 = 0
  }

  /// Up to `limit` suggestions, best first: the typed word when it is a word, corrections and completions.
  /// `context` (the words before this one) sets each language's prior and promotes the words that often
  /// follow the previous one.
  public func suggestions(for typed: [TypedKey], context: TypingContext = .empty, limit: Int = 3) -> [Suggestion] {
    let literal = String(typed.map(\.character))
    guard !Lexicon.fold(literal).isEmpty else { return [] }
    var out = ranking(for: typed, context: context).bar
    // the literal word keeps a slot even when it is not a word, so it can always be chosen as typed
    if !out.prefix(limit).contains(where: { $0.word == literal }) {
      let kept = out.first { $0.word == literal } ?? Suggestion(word: literal, kind: .typed, score: -.infinity)
      out.insert(kept, at: min(out.count, limit - 1))
    }
    return Array(out.prefix(limit))
  }

  /// Every word the letters typed could be, best first.
  struct Ranking {
    /// Finished words and completions, as the bar ranks them.
    var bar: [Suggestion]
    /// Words one letter longer than what was typed, scored as corrections (a last letter left off).
    var lastLetter: [Suggestion]
    /// The finished words that are not the letters as typed, at their score as a correction. The bar holds each
    /// word once, at its best score, which for some is as a completion of fewer letters ("belive": believe).
    var corrections: [Suggestion]
    /// Those of them with a letter missing where the typist paused, at their best score as one. Empty without a pause.
    var afterPause: [Suggestion]
  }

  /// What `search` depends on besides the keys.
  private var searchTuning: [Double] {
    [touchStd, neighbourFloor, neighbourCutoff, editPenalty, substitutionPenalty, vowelSubstitutionPenalty, firstTouchPenalty, Double(beamWidth), Double(maxEdits)]
  }

  /// What a ranking depends on besides the keys, the words before them and the search.
  private var rankTuning: [Double] {
    searchTuning + [frequencyWeight, completionPenalty, Double(minCompletionPrefix), properNounPenalty, acronymPenalty, bigramWeight,
                    lastLetterPenalty, languagePrior.otherLanguage, languagePrior.cap, languagePrior.shortWordCap, followerLanguageGap,
                    contextWeight, contextCap, personalUnigramWeight, personalUnigramWarmup, personalUnigramCap,
                    personalBigramPrior, personalContextWeight, personalContextCap, pauseRatio]
      + (languagePrior.recentLanguage.map { $0.unicodeScalars.map { Double($0.value) } } ?? [])
  }

  func ranking(for typed: [TypedKey], context: TypingContext) -> Ranking {
    let tuning = rankTuning, ids = lexicons.map { ObjectIdentifier($0) }
    let pid = personal.map { ObjectIdentifier($0) }, pver = personal?.version ?? 0
    memoLock.lock()
    let memo = rankMemo
    memoLock.unlock()
    if let m = memo, m.keys == typed, m.context == context, m.tuning == tuning, m.lexicons == ids, m.personalID == pid, m.personalVersion == pver { return m.ranking }
    let r = rank(typed, context: context)
    memoLock.lock()
    rankMemo = (typed, context, tuning, ids, pid, pver, r)
    memoLock.unlock()
    return r
  }

  private func rank(_ typed: [TypedKey], context: TypingContext) -> Ranking {
    let literal = String(typed.map(\.character))
    let personalSnap = personal?.knownLexiconSnapshot(excluding: lexicons)
    let personalLex = personalSnap?.lexicon
    let allLexicons = lexicons + (personalLex.map { [$0] } ?? [])
    let states = search(typed, allLexicons: allLexicons, personalLex: personalLex, personalKnownVersion: personalSnap?.version ?? 0)
    var scored: [String: Suggestion] = [:], lastLetter: [String: Suggestion] = [:], corrections: [String: Suggestion] = [:]
    var afterPause: [String: Suggestion] = [:]
    let pauses = longPauses(typed)
    let literalLower = literal.lowercased(), typedLower = literal == literalLower
    let priors = languagePrior.priors(lexicons, primary: layout.language.rawValue, context: context)
    let followed = followerLanguages(context)
    let bonuses = lexicons.indices.map { bigramWeight > 0 && followed[$0] ? context.followerBonus(in: lexicons[$0], weight: bigramWeight) : [:] }
    let slices = contextSlices(for: context, followed: followed)
    let personalFollowers = personal?.followers(of: context.previous, sentenceStart: context.sentenceStart)
    func offer(_ word: String, _ kind: Suggestion.Kind, _ raw: Double, lastLetter missed: Bool = false, atPause: Bool = false) {
      var score = raw
      if typedLower {
        switch EntryCase(word) {
        case .lower: break
        case .name: score -= properNounPenalty
        case .acronym: score -= properNounPenalty + acronymPenalty
        }
      }
      let w = Self.applyCase(of: literal, to: word), key = w.lowercased()
      if missed {
        if let old = lastLetter[key], old.score >= score { return }
        lastLetter[key] = Suggestion(word: w, kind: kind, score: score)
        return
      }
      if kind == .correction, (corrections[key]?.score ?? -.infinity) < score {
        corrections[key] = Suggestion(word: w, kind: kind, score: score)
      }
      if kind == .correction, atPause, (afterPause[key]?.score ?? -.infinity) < score {
        afterPause[key] = Suggestion(word: w, kind: kind, score: score)
      }
      if let old = scored[key], old.score >= score { return }
      scored[key] = Suggestion(word: w, kind: kind, score: score)
    }
    for s in states {
      let isPersonal = s.lex >= lexicons.count
      let lex = allLexicons[s.lex]
      let lang = isPersonal ? 0.0 : priors[s.lex]
      let bonus = isPersonal ? [:] : bonuses[s.lex]
      // finished words: keys equal to the prefix
      var i = s.range.lowerBound
      while i < s.range.upperBound, lex.keyLength(i) == s.prefix.count {
        let f = lex.frequency(i)
        let w = lex.word(i)
        if f > 0 || w.lowercased() == literalLower {
          // the word as typed only when the bar would write it exactly so ("i'm" is not "I'm")
          let kind: Suggestion.Kind = Self.applyCase(of: literal, to: w) == literal ? .typed : .correction
          let wordPrior = isPersonal ? personalOnlyPrior(w) : blendedPrior(f, word: w)
          let baseCtx = isPersonal ? 0.0 : contextScore(s.lex, i, slices: slices, bonuses: bonuses)
          let ctx = blendedContext(base: baseCtx, word: w, wordPrior: wordPrior, followers: personalFollowers)
          offer(w, kind, -s.cost + wordPrior + lang + ctx, atPause: s.missed & pauses != 0)
        }
        i += 1
      }
      // completions: the commonest longer words in the range, and the likely next words that complete it
      if s.prefix.count >= minCompletionPrefix || !bonus.isEmpty {
        var seen = Set<Int>()
        let followers = bonus.keys.filter { $0 >= i && $0 < s.range.upperBound }.map { ($0, lex.frequency($0)) }
        let common: [(Int, Int)]
        if s.prefix.count >= minCompletionPrefix {
          if isPersonal, let model = personal {
            common = model.topLexiconEntries(in: lex, range: i..<s.range.upperBound, limit: 3)
          } else {
            common = commonest(lex, s.prefix, i..<s.range.upperBound)
          }
        } else {
          common = []
        }
        for (j, f) in common + followers where seen.insert(j).inserted {
          let extra = lex.keyLength(j) - s.prefix.count
          let w = lex.word(j)
          let wordPrior = isPersonal ? personalOnlyPrior(w) : blendedPrior(f, word: w)
          let baseCtx = isPersonal ? 0.0 : contextScore(s.lex, j, slices: slices, bonuses: bonuses)
          let ctx = blendedContext(base: baseCtx, word: w, wordPrior: wordPrior, followers: personalFollowers)
          offer(w, .completion, -s.cost + wordPrior - completionPenalty * Double(extra) - 0.5 + lang + ctx)
        }
      }
      // a last letter left off: the words one letter longer, at the cost of a letter missed inside a word
      if lastLetterPenalty < .infinity, s.edits < maxEdits, !s.prefix.isEmpty {
        for (x, r) in lex.children(s.prefix, in: i..<s.range.upperBound) {
          let cost = x == s.prefix.last ? lastLetterPenalty * 0.5 : lastLetterPenalty
          var j = r.lowerBound
          while j < r.upperBound, lex.keyLength(j) == s.prefix.count + 1 {
            let f = lex.frequency(j)
            if f > 0 {
              let w = lex.word(j)
              let wordPrior = isPersonal ? personalOnlyPrior(w) : blendedPrior(f, word: w)
              let baseCtx = isPersonal ? 0.0 : contextScore(s.lex, j, slices: slices, bonuses: bonuses)
              let ctx = blendedContext(base: baseCtx, word: w, wordPrior: wordPrior, followers: personalFollowers)
              offer(w, .correction, -s.cost - cost + wordPrior + lang + ctx, lastLetter: true)
            }
            j += 1
          }
        }
      }
    }
    // 1+ letter completions from personal followers of the previous word (so "see you s" offers "soon" and
    // "open f" offers "fluide" even when the built-in lexicon lacks that pair).
    let typedFolded = Lexicon.fold(literal)
    if let model = personal, let pf = personalFollowers, !pf.counts.isEmpty, !typedFolded.isEmpty {
      for (key, _) in pf.counts {
        let folded = Lexicon.fold(key)
        guard folded.count > typedFolded.count, folded.starts(with: typedFolded) else { continue }
        guard let cand = personalCompletionWord(key, display: pf.display[key], priors: priors, slices: slices, bonuses: bonuses, model: model) else { continue }
        let extra = folded.count - typedFolded.count
        let ctx = blendedContext(base: cand.baseCtx, word: cand.word, wordPrior: cand.prior, followers: pf)
        offer(cand.word, .completion, cand.prior - completionPenalty * Double(extra) - 0.5 + cand.lang + ctx)
      }
    }
    // Personally frequent completions (including built-in words outside a prefix's static top-3 shortlist)
    // in contexts without matching followers, once `minCompletionPrefix` letters are typed.
    if let model = personal, typedFolded.count >= minCompletionPrefix {
      for item in model.topWords(matchingFoldedPrefix: typedFolded, limit: 3) {
        let folded = Lexicon.fold(item.key)
        guard folded.count > typedFolded.count else { continue }
        guard let cand = personalCompletionWord(item.key, display: item.display, priors: priors, slices: slices, bonuses: bonuses, model: model) else { continue }
        let extra = folded.count - typedFolded.count
        let ctx = blendedContext(base: cand.baseCtx, word: cand.word, wordPrior: cand.prior, followers: personalFollowers)
        offer(cand.word, .completion, cand.prior - completionPenalty * Double(extra) - 0.5 + cand.lang + ctx)
      }
    }
    // ties by word: a dictionary's order changes from one launch to the next
    func sorted(_ d: [String: Suggestion]) -> [Suggestion] { d.values.sorted { $0.score != $1.score ? $0.score > $1.score : $0.word < $1.word } }
    return Ranking(bar: sorted(scored), lastLetter: sorted(lastLetter), corrections: sorted(corrections), afterPause: sorted(afterPause))
  }

  /// The touches that landed long after the one before them, a bit each: `pauseRatio` times the word's median gap or
  /// more, where one more tap would fit. None before three gaps are known, for a pause of `longestPause` or more (the
  /// typist stopped to think), or in a word with a key that is not one plain letter (an apostrophe takes a page of its own).
  func longPauses(_ typed: [TypedKey]) -> UInt64 {
    let gaps = typed.compactMap(\.gap).sorted()
    guard gaps.count >= 3, typed.allSatisfy({ Lexicon.fold(String($0.character)).count == 1 }) else { return 0 }
    let median = (gaps[(gaps.count - 1) / 2] + gaps[gaps.count / 2]) / 2
    var out: UInt64 = 0
    for (n, key) in typed.enumerated() {
      if let g = key.gap, median > 0, g >= pauseRatio * median, g < Self.longestPause { out |= 1 << UInt64(n) }
    }
    return out
  }

  static let longestPause: TimeInterval = 1.5

  /// The three commonest words that start with `prefix` and go on, within `range` (the prefix's own entries).
  /// One and two letters are read from the lexicon's table: their ranges run to thousands of words, more than a
  /// scan per key can read, and the scan's cut-off dropped the common words late in the alphabet ("could" from "co").
  func commonest(_ lex: Lexicon, _ prefix: [UInt8], _ range: Range<Int>) -> [(Int, Int)] {
    prefix.count <= 2 ? lex.commonest(after: prefix) : topFrequencies(lex, range, 3)
  }

  /// The replacement autocorrect should apply when the word is finished, or nil to leave it as typed.
  public func autocorrection(for typed: [TypedKey], learned: Set<String> = [], context: TypingContext = .empty) -> String? {
    let literal = String(typed.map(\.character))
    let lower = literal.lowercased()
    guard Lexicon.fold(literal).count >= 1, !learned.contains(lower), !learned.contains(Self.straightApostrophes(lower)) else { return nil }
    // the search sees letters only, so a correction would drop the digits ("hello1" -> "hello")
    guard !literal.contains(where: \.isNumber) else { return nil }
    if lower == "i", lexicons.contains(where: { $0.language == "en" }) { return "I" }
    guard typed.count >= 2 else { return nil }
    // a capitalised word in mid-sentence is likely a name the lists lack ("Figma", "Susan"): left as typed
    // (ios/AUTOCORRECT.md item 8) rather than turned into a word ("Usan") or another name ("Kian" -> "Lian");
    // the bar still offers the corrections ("Londno": London)
    // a real word, as typed, stays, unless it is a rare spelling of a common word with an apostrophe or
    // accent ("cant", "ano") or an i that should be I ("i'm"); a missing accent or apostrophe on a non-word
    // ("cancion", "dont") is corrected below
    if isWord(literal) {
      return !context.sentenceStart && Self.isTitleCase(literal) ? nil : markedVariant(of: literal) ?? ambiguousTap(typed, context: context)
    }
    // a word outside the built-in lists that the user typed and kept several times stops being corrected (#191)
    if personal?.isKnown(literal) == true { return nil }
    // a possessive of a real word ("parents'", "Tom's") keeps its apostrophe
    for suffix in ["'", "'s"] where Self.straightApostrophes(lower).hasSuffix(suffix) {
      if isWord(String(literal.dropLast(suffix.count))) { return nil }
    }
    // a stretched word is left as typed; with a run of exactly `stretchedRun` the only correction is the same
    // letters with that run one shorter
    let runs = Self.letterRuns(lower)
    let longest = runs.map(\.count).max() ?? 0
    // four or more in a row, or nothing but the one letter ("Mmm", "ooo"), is never a slip on a double letter
    if longest > stretchedRun || (longest == stretchedRun && runs.count == 1) { return nil }
    // compared by letters alone, as the lists spell the word with a straight apostrophe or an accent the
    // typist left to autocorrect ("i’lll": I'll)
    let oneTapFewer: Set<[UInt8]>? = longest == stretchedRun
      ? Set(runs.filter { $0.count == stretchedRun }.map { run in Lexicon.fold(String(lower[..<run.startIndex] + lower[lower.index(after: run.startIndex)...])) })
      : nil
    // two words with the space between them left out ("needsme"); a capitalised word in mid-sentence is a name
    let pair = context.sentenceStart || !Self.isTitleCase(literal) ? missingSpace(in: literal, context: context) : nil
    // look past the bar's three slots: completions may fill them, but only a correction autocorrects
    let all = suggestions(for: typed, context: context, limit: 10)
    // a last letter left off competes with the corrections of the same length ("som": some against son)
    let rank = ranking(for: typed, context: context)
    let candidates = [rank.corrections.first, rank.lastLetter.first].compactMap { $0 }
    guard let best = candidates.max(by: { $0.score < $1.score }) else { return pair?.words }
    if let pair, pair.score >= best.score { return pair.words }
    // two words run together whose pair, if any, lost, and whose best correction is unlikely: a compound the lists
    // lack, left as typed
    if best.score < compoundFloor, isCompound(literal) { return nil }
    /// A stretched word loses one tap and no more; a capitalised word in mid-sentence is likely a name
    /// (ios/AUTOCORRECT.md item 8): it may become a name the lists know ("Britian" -> "Britain") but never a common
    /// word ("Figma" -> "Firma", "Susan" -> "Usan"). An unknown name can still become a known one ("Kian" -> "Lian");
    /// never correcting names lost 1.9 points of RealTypoEval's English fixes for two fewer changed words in 14,000 of
    /// correct text.
    let staysName = !context.sentenceStart && Self.isTitleCase(literal)
    func allowed(_ word: String) -> Bool {
      oneTapFewer?.contains(Lexicon.fold(word)) != false && (!staysName || isNameEntry(word))
    }
    guard allowed(best.word) else { return nil }
    // two different words about as likely as each other ("ica": ova against ice): the letters stay
    let others = (rank.corrections + rank.lastLetter).filter { $0.word.lowercased() != best.word.lowercased() }
    if let second = others.map(\.score).max(), best.score - second < runnerUpLead { return nil }
    // a word one letter longer is in the bar as a completion too, at its score there ("agre": agree beside agreed)
    let shown = all.first { $0.word.lowercased() == best.word.lowercased() }?.score ?? best.score
    if let longer = all.first(where: { $0.kind == .completion }), longer.word.lowercased() != best.word.lowercased(),
       longer.score - max(best.score, shown) >= completionLead { return nil }
    let typedScore = all.first { $0.kind == .typed }?.score ?? -.infinity
    guard typedScore == -.infinity ? best.score >= correctionFloor : best.score - typedScore >= autocorrectMargin else { return nil }
    // the letters are changed either way: to the word whose missing letter falls where the typist paused, if it is close
    if let paused = rank.afterPause.first(where: { allowed($0.word) }), best.score - paused.score < pauseCredit { return paused.word }
    return best.word
  }

  /// Frequency steps (0-255) a spelling with an apostrophe or accent must beat the word as typed by to replace
  /// it. From the lists: the rare words that should change sit 88 to 154 steps under their marked spelling
  /// (anos/años 88, cant/can't 90, wont/won't 108, whats/what's 154); the common words that must stay sit at
  /// most 52 under (ill/I'll 52, lets/let's 39, id/I'd 37) or above it (were/we're, como/cómo).
  public var markedVariantGap = 80

  /// For a real word typed with plain letters, the much commoner spelling of the same letters with an
  /// apostrophe or accent; for "i'm", "i'll" and the like, the capital I. Nil to leave the word as typed.
  func markedVariant(of literal: String) -> String? {
    let lower = Self.straightApostrophes(literal.lowercased())
    let key = Lexicon.fold(literal)
    if lower.hasPrefix("i'"), literal.first == "i" {
      // the capital only: a curly apostrophe typed stays ("i’m" -> "I’m")
      for lex in lexicons where lex.exactRange(key).contains(where: { lex.word($0).lowercased() == lower && lex.word($0).hasPrefix("I'") }) {
        return "I" + literal.dropFirst()
      }
    }
    guard literal.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }  // marks the user typed stay
    var typed = -1, best: (word: String, frequency: Int)?
    for lex in lexicons {
      for i in lex.exactRange(key) {
        let w = lex.word(i), f = lex.frequency(i)
        if w.lowercased() == lower { typed = max(typed, f); continue }
        guard EntryCase(w) == .lower, !w.allSatisfy(\.isASCII) || w.contains("'") else { continue }
        if best == nil || f > best!.frequency { best = (w, f) }
      }
    }
    guard let b = best, b.frequency - typed >= markedVariantGap else { return nil }
    return Self.applyCase(of: literal, to: b.word)
  }

  /// `word` is in a lexicon as written, ignoring case and which apostrophe was typed ("don’t").
  func isWord(_ word: String) -> Bool {
    let lower = Self.straightApostrophes(word.lowercased())
    let key = Lexicon.fold(word)
    guard !key.isEmpty else { return false }
    return lexicons.contains { lex in lex.exactRange(key).contains { lex.word($0).lowercased() == lower } }
  }

  /// "Figma": a capital first and lowercase after (not "NASA", which typing in capitals produces).
  static func isTitleCase(_ s: String) -> Bool {
    guard let f = s.first, f.isUppercase else { return false }
    return s.dropFirst().contains(where: \.isLowercase)
  }

  /// `word` is a lexicon entry spelled as a name, exactly as written ("London"; not "FIMA" or "Dogma").
  func isNameEntry(_ word: String) -> Bool {
    guard EntryCase(word) == .name else { return false }
    let key = Lexicon.fold(word)
    if lexicons.contains(where: { lex in lex.exactRange(key).contains { lex.word($0) == word } }) { return true }
    if let model = personal, let norm = PersonalLanguageModel.normalize(word),
       model.isKnown(norm), EntryCase(model.displayWord(for: norm)) == .name {
      return true
    }
    return false
  }

  /// The ways `literal` cuts into two words of one lexicon, each a lowercase word the bar may suggest (frequency
  /// above 0; not a name or an acronym: "saaame" is not "SAA" and "Ame"): (lexicon, first entry, second entry).
  func twoWords(_ literal: String, minPart: Int = 1) -> [(lex: Int, first: Int, second: Int)] {
    let letters = Array(literal)
    guard minPart < letters.count, letters.count >= 2 * max(1, minPart), letters.allSatisfy(\.isLetter) else { return [] }
    var out: [(lex: Int, first: Int, second: Int)] = []
    for cut in max(1, minPart)..<letters.count where letters.count - cut >= minPart {
      let a = String(letters[..<cut]), b = String(letters[cut...])
      for (n, lex) in lexicons.enumerated() {
        guard let ea = lex.entry(of: a), lex.frequency(ea) > 0, EntryCase(lex.word(ea)) == .lower,
              let eb = lex.entry(of: b), lex.frequency(eb) > 0, EntryCase(lex.word(eb)) == .lower else { continue }
        out.append((n, ea, eb))
      }
    }
    return out
  }

  /// "needsme" -> "needs me": the likeliest pair of words `literal` is with a space left out, the second (two
  /// letters or more: "Mary" is not "Mar y") among the words that most often follow the first, scored as
  /// `missingSpacePenalty` says; nil when there is none.
  func missingSpace(in literal: String, context: TypingContext) -> (words: String, score: Double)? {
    guard missingSpacePenalty < .infinity else { return nil }
    let cuts = twoWords(literal).filter { lexicons[$0.lex].keyLength($0.second) >= 2 }
    guard !cuts.isEmpty else { return nil }
    let priors = languagePrior.priors(lexicons, primary: layout.language.rawValue, context: context)
    let followed = followerLanguages(context)
    let bonuses = lexicons.indices.map { bigramWeight > 0 && followed[$0] ? context.followerBonus(in: lexicons[$0], weight: bigramWeight) : [:] }
    let slices = contextSlices(for: context, followed: followed)
    var best: (words: String, score: Double)?
    for (n, a, b) in cuts {
      let lex = lexicons[n]
      guard let f = lex.followers(of: a).first(where: { $0.entry == b }) else { continue }
      let bonus = contextScore(n, a, slices: slices, bonuses: bonuses)
      let score = prior(lex.frequency(a)) + priors[n] + bonus + f.logProbability - missingSpacePenalty
      if best == nil || score > best!.score { best = (lex.word(a) + " " + lex.word(b), score) }
    }
    return best.map { (Self.applyCase(of: literal, to: $0.words), $0.score) }
  }

  /// For a real word as typed, the word one touch near the edge of its key makes with the neighbouring key, when
  /// that word is far likelier here (`ambiguousTapCost`, `ambiguousTapGap`); nil to leave the word.
  func ambiguousTap(_ typed: [TypedKey], context: TypingContext) -> String? {
    guard ambiguousTapCost > -.infinity else { return nil }
    let literal = String(typed.map(\.character)), lower = literal.lowercased()
    let keys = typed.map { Lexicon.fold(String($0.character)) }
    guard keys.allSatisfy({ $0.count == 1 }) else { return nil }
    let letters = keys.map { $0[0] }
    let priors = languagePrior.priors(lexicons, primary: layout.language.rawValue, context: context)
    let followed = followerLanguages(context)
    let bonuses = lexicons.indices.map { bigramWeight > 0 && followed[$0] ? context.followerBonus(in: lexicons[$0], weight: bigramWeight) : [:] }
    let slices = contextSlices(for: context, followed: followed)
    let personalFollowers = personal?.followers(of: context.previous, sentenceStart: context.sentenceStart)
    let typedLower = literal == lower
    /// The best entry spelled by `key` (only `exactly` when given), scored as the bar scores a finished word.
    func best(_ key: [UInt8], exactly: String? = nil) -> (word: String, score: Double)? {
      var out: (word: String, score: Double)?
      for (n, lex) in lexicons.enumerated() {
        for i in lex.exactRange(key) where lex.frequency(i) > 0 {
          let w = lex.word(i)
          if let e = exactly, w.lowercased() != e { continue }
          let baseCtx = contextScore(n, i, slices: slices, bonuses: bonuses)
          let wp = blendedPrior(lex.frequency(i), word: w)
          var s = wp + priors[n] + blendedContext(base: baseCtx, word: w, wordPrior: wp, followers: personalFollowers)
          if typedLower, EntryCase(w) != .lower { s -= properNounPenalty + (EntryCase(w) == .acronym ? acronymPenalty : 0) }
          if out == nil || s > out!.score { out = (w, s) }
        }
      }
      return out
    }
    guard let base = best(letters, exactly: lower) else { return nil }
    let unit = Double(layout.unitWidth)
    var found: (word: String, score: Double)?
    for (i, t) in typed.enumerated() {
      guard let p = t.point else { continue }
      for (c, cost) in letterOptions(letters[i], p, unit: unit) where c != letters[i] && cost <= ambiguousTapCost {
        var k = letters
        k[i] = c
        guard let w = best(k), w.score - cost - base.score >= ambiguousTapGap else { continue }
        if found == nil || w.score - cost > found!.score { found = (w.word, w.score - cost) }
      }
    }
    return found.map { Self.applyCase(of: literal, to: $0.word) }
  }

  /// `literal` is two words of one lexicon, each three letters or more ("changelog": change, log).
  func isCompound(_ literal: String) -> Bool {
    !twoWords(literal, minPart: 3).isEmpty
  }

  /// The lexicons spell apostrophes straight; the long press types the curly one.
  /// The stretches of one letter repeated, each as a slice of `s` ("boook": b, ooo, k).
  static func letterRuns(_ s: String) -> [Substring] {
    var runs: [Substring] = [], start = s.startIndex
    for i in s.indices.dropFirst() where s[i] != s[start] {
      runs.append(s[start..<i])
      start = i
    }
    if start < s.endIndex { runs.append(s[start...]) }
    return runs
  }

  static func straightApostrophes(_ s: String) -> String { s.replacingOccurrences(of: "’", with: "'") }

  /// The likeliest next words before anything of the next word is typed, best first: the words that most
  /// often follow the previous one (or start a sentence), in the language the context is written in.
  /// When a personal model is present, blends its follower counts with the built-in distribution via Dirichlet
  /// interpolation: `P(w | prev) = (K * P_base(w | prev) + c(prev, w)) / (K + C(prev))`.
  public func predictions(context: TypingContext, limit: Int = 3) -> [Suggestion] {
    let priors = languagePrior.priors(lexicons, primary: layout.language.rawValue, context: context)
    let followed = followerLanguages(context)
    let pf = personal?.followers(of: context.previous, sentenceStart: context.sentenceStart)
    let pCounts = pf?.counts ?? [:]
    let pTotal = Double(pf?.total ?? 0)
    let kPrior = max(0.01, personalBigramPrior)
    // Track per-word (best display word, best built-in P_base * exp(langPrior), best langPrior).
    var best: [String: Suggestion] = [:]
    if pTotal > 0, let model = personal {
      var baseProb: [String: (word: String, pBase: Double, lang: Double)] = [:]
      for (n, lex) in lexicons.enumerated() where followed[n] {
        for f in context.followers(in: lex) {
          let w = lex.word(f.entry), key = Self.straightApostrophes(w.lowercased())
          let p = exp(f.logProbability)
          let weighted = f.logProbability + priors[n]
          if let old = baseProb[key], log(max(old.pBase, 1e-12)) + old.lang >= weighted { continue }
          baseProb[key] = (w, p, priors[n])
        }
      }
      var allKeys = Set(baseProb.keys)
      for (k, _) in pCounts {
        if baseProb[k] != nil || model.isKnown(k) || builtInDisplayAndLang(k, priors: priors) != nil {
          allKeys.insert(k)
        }
      }
      for key in allKeys {
        let count = Double(pCounts[key] ?? 0)
        let word: String, pBase: Double, lang: Double
        if let b = baseProb[key] {
          word = b.word; pBase = b.pBase; lang = b.lang
        } else if let info = builtInDisplayAndLang(key, priors: priors) {
          word = info.word; pBase = 0; lang = info.lang
        } else {
          word = pf?.display[key] ?? key; pBase = 0; lang = 0
        }
        let blended = (kPrior * pBase + count) / (kPrior + pTotal)
        guard blended > 0 else { continue }
        best[key] = Suggestion(word: word, kind: .prediction, score: log(blended) + lang)
      }
    } else {
      for (n, lex) in lexicons.enumerated() where followed[n] {
        for f in context.followers(in: lex) {
          let w = lex.word(f.entry), score = f.logProbability + priors[n]
          if let old = best[w.lowercased()], old.score >= score { continue }
          best[w.lowercased()] = Suggestion(word: w, kind: .prediction, score: score)
        }
      }
    }
    // no word is known to follow the last one ("benchmark", a name): the commonest words of the language being
    // written (blended with personal unigrams), rather than an empty bar
    if best.isEmpty {
      for (n, lex) in lexicons.enumerated() {
        for (i, f) in lex.commonestWords() {
          let w = lex.word(i), score = blendedPrior(f, word: w) + priors[n]
          if let old = best[w.lowercased()], old.score >= score { continue }
          best[w.lowercased()] = Suggestion(word: w, kind: .prediction, score: score)
        }
      }
      if let model = personal {
        for (w, _) in model.topWords(limit: limit) {
          let key = Self.straightApostrophes(w.lowercased())
          let score: Double
          if let info = builtInDisplayAndLang(key, priors: priors) {
            score = blendedPrior(info.freq, word: info.word) + info.lang
            if let old = best[key], old.score >= score { continue }
            best[key] = Suggestion(word: info.word, kind: .prediction, score: score)
          } else {
            score = personalOnlyPrior(w)
            if let old = best[key], old.score >= score { continue }
            best[key] = Suggestion(word: w, kind: .prediction, score: score)
          }
        }
      }
    }
    return Array(best.values.sorted { $0.score != $1.score ? $0.score > $1.score : $0.word < $1.word }.prefix(limit))
  }

  /// Which lexicons' next-word statistics count after `context`. All of them while the language the last
  /// `followerWindow` words are likeliest in has the previous word as a word ("me", "buenos": English knows
  /// both), and otherwise only the languages within `followerLanguageGap` of that one by those words: a word the
  /// language being written lacks is a slip or a chat spelling there ("te" for "the", "u"), and what follows it
  /// in another language describes a sentence nobody is writing. The last words, not the whole context, so that
  /// two words in another language ("I told her que te") switch.
  func followerLanguages(_ context: TypingContext) -> [Bool] {
    let all = lexicons.map { _ in true }
    guard followerLanguageGap < .infinity, lexicons.count > 1, let previous = context.previous,
          Lexicon.fold(previous).count <= Self.followerShortWord else { return all }
    let recent = TypingContext(words: Array(context.words.suffix(Self.followerWindow)), sentenceStart: context.sentenceStart)
    let priors = languagePrior.priors(lexicons, primary: layout.language.rawValue, context: recent)
    guard let best = priors.indices.max(by: { priors[$0] < priors[$1] }), lexicons[best].entry(of: previous) == nil else { return all }
    return priors.map { $0 >= -followerLanguageGap }
  }

  /// The words before the cursor `followerLanguages` reads: two words of another language in a row switch, and
  /// the previous word and the one before it tell an English "for te" from a Spanish "que te".
  static let followerWindow = 2
  /// The longest previous word `followerLanguages` holds to the language being written: the log's words were
  /// one and two letters (u, o, e, te, le). Any length lost 26 Spanish next words on RealTypoEval's Tatoeba
  /// sentences for 3 gained ("tom tiene": English knows Tom, not tiene).
  static let followerShortWord = 2

  /// Pre-resolves each lexicon's CTXT slice for `context` once per ranking call (zero allocations).
  func contextSlices(for context: TypingContext, followed: [Bool]) -> [Lexicon.ContextSlice?] {
    guard bigramWeight > 0, contextWeight > 0 else { return [Lexicon.ContextSlice?](repeating: nil, count: lexicons.count) }
    return lexicons.indices.map { n in
      let lex = lexicons[n]
      guard followed[n], lex.contextCount > 0 else { return nil }
      if let prev = context.previous {
        guard let e = lex.entry(of: prev) else { return nil }
        return lex.contextSlice(for: e)
      }
      return context.sentenceStart ? lex.contextSlice(for: nil) : nil
    }
  }

  /// Context score for candidate `entry` in `lexicons[n]`: anchored signed PMI from the version 3 CTXT section
  /// when active (`min(contextCap, max(0, pmi - backoff))`, 0 for unseen pairs), falling back to the legacy top-24
  /// BIGR follower lift on v1/v2 lexicons or when `contextWeight == 0`.
  func contextScore(_ n: Int, _ entry: Int, slices: [Lexicon.ContextSlice?], bonuses: [[Int: Double]]) -> Double {
    let lex = lexicons[n]
    guard contextWeight > 0, lex.contextCount > 0 else { return bonuses[n][entry] ?? 0 }
    guard let slice = slices[n], let pmi = lex.contextPair(entry, in: slice) else { return 0 }
    return contextWeight * min(contextCap, max(0, pmi - slice.backoff))
  }

  static let vowels: Set<UInt8> = Set("aeiou".utf8)

  func prior(_ f: Int) -> Double { frequencyWeight * (Double(f) / 255 - 1) }

  /// Non-negative Bayesian log-odds lift from personal unigram counts, keeping unseen words at their exact
  /// built-in `prior(f)` so calibrated floors (`correctionFloor`, `compoundFloor`) never drift.
  func blendedPrior(_ f: Int, word: String) -> Double {
    let base = prior(f)
    guard let model = personal, personalUnigramWeight > 0, personalUnigramCap > 0 else { return base }
    let total = model.totalWords
    guard total > 0 else { return base }
    let count = model.unigramCount(word)
    guard count > 0 else { return base }
    let pPersonal = Double(count) / Double(total + 50)
    let pBase = 0.15 * exp(base)
    let lambda = min(0.95, personalUnigramWeight * Double(total) / (Double(total) + personalUnigramWarmup))
    let lift = min(personalUnigramCap, log(1 + (lambda / (1 - lambda)) * (pPersonal / max(pBase, 1e-6))))
    return min(0.5, base + lift)
  }

  /// Prior for a personal-only known word (not in any built-in lexicon), on the same `[-8, 0]` nat scale as `prior(f)`.
  func personalOnlyPrior(_ word: String) -> Double {
    guard let model = personal else { return -6.5 }
    let total = model.totalWords, count = model.unigramCount(word)
    let p = Double(max(1, count)) / Double(total + 50)
    return max(-6.5, min(-0.5, log(p / 0.15)))
  }

  /// Combines built-in context score with personal bigram conditional-probability lift (non-negative, capped at
  /// `personalContextCap`). Using `P_personal(word | prev)` directly rather than PMI divided by the user's own
  /// unigram share ensures repeating a phrase strengthens its suggestion instead of shrinking the lift.
  func blendedContext(base: Double, word: String, wordPrior: Double,
                      followers: (counts: [String: UInt32], total: UInt32, display: [String: String])?) -> Double {
    guard let pf = followers, pf.total > 0, personalContextWeight > 0, personalContextCap > 0,
          let key = PersonalLanguageModel.normalize(word), let pairCount = pf.counts[key], pairCount > 0 else {
      return base
    }
    let pCond = Double(pairCount) / (Double(pf.total) + 5.0)
    let target = log(max(pCond, 1e-6) / 0.15)
    let lift = max(0, target - wordPrior)
    let pBonus = min(personalContextCap, personalContextWeight * lift)
    return max(base, pBonus)
  }

  /// Best matching built-in lexicon entry for `key` (returns nil if no built-in lexicon has it with frequency > 0).
  private func builtInDisplayAndLang(_ key: String, priors: [Double]) -> (word: String, freq: Int, lang: Double, lexIndex: Int, entry: Int)? {
    var best: (word: String, freq: Int, lang: Double, lexIndex: Int, entry: Int)?
    for (n, lex) in lexicons.enumerated() {
      guard let e = lex.entry(of: key), lex.frequency(e) > 0 else { continue }
      let f = lex.frequency(e)
      let score = prior(f) + priors[n]
      if let old = best, prior(old.freq) + old.lang >= score { continue }
      best = (lex.word(e), f, priors[n], n, e)
    }
    return best
  }

  /// Resolves a personal follower `key` as a completion candidate (either via built-in lexicon or as a known personal word).
  private func personalCompletionWord(_ key: String, display: String?, priors: [Double], slices: [Lexicon.ContextSlice?],
                                      bonuses: [[Int: Double]], model: PersonalLanguageModel) -> (word: String, prior: Double, lang: Double, baseCtx: Double)? {
    if let info = builtInDisplayAndLang(key, priors: priors) {
      let baseCtx = contextScore(info.lexIndex, info.entry, slices: slices, bonuses: bonuses)
      return (info.word, blendedPrior(info.freq, word: info.word), info.lang, baseCtx)
    }
    guard model.isKnown(key) else { return nil }
    let w = display ?? model.displayWord(for: key)
    return (w, personalOnlyPrior(w), 0.0, 0.0)
  }

  func search(_ typed: [TypedKey]) -> [State] {
    let snap = personal?.knownLexiconSnapshot(excluding: lexicons)
    let plex = snap?.lexicon
    return search(typed, allLexicons: lexicons + (plex.map { [$0] } ?? []), personalLex: plex, personalKnownVersion: snap?.version ?? 0)
  }

  func search(_ typed: [TypedKey], allLexicons: [Lexicon], personalLex: Lexicon?, personalKnownVersion: UInt64) -> [State] {
    let u = Double(layout.unitWidth)
    // apostrophes and hyphens are not in the keys; œ, æ and ß are two letters there ("coeur"), each a typed key
    let letters = typed.flatMap { t in Lexicon.fold(String(t.character)).map { (t, $0) } }
    let keys = letters.map(\.0), tuning = searchTuning, ids = lexicons.map { ObjectIdentifier($0) }
    let plexID = personalLex.map { ObjectIdentifier($0) }
    memoLock.lock()
    let memo = searchMemo
    memoLock.unlock()
    // beams[n]: the beam before letter n. Carried on from the last search as far as the keys are the same
    var beams: [[State]] = [allLexicons.indices.map { State(lex: $0, range: 0..<allLexicons[$0].count, prefix: [], cost: 0, edits: 0) }]
    if let m = memo, m.tuning == tuning, m.lexicons == ids, m.personalLexID == plexID, m.personalKnownVersion == personalKnownVersion {
      var same = 0
      while same < min(m.keys.count, keys.count), m.keys[same] == keys[same] { same += 1 }
      beams = Array(m.beams.prefix(same + 1))
    }
    for n in (beams.count - 1)..<letters.count {
      let (t, h) = letters[n], beam = beams[n]
      guard !beam.isEmpty else { beams.append([]); continue }
      let options = letterOptions(h, t.point, unit: u)
      // two letters swapped ("becuase"): the states before the last letter that took this one first, then it
      var next: [State] = []
      if n >= 1 {
        let h1 = letters[n - 1].1
        for s in beams[n - 1] where s.edits < maxEdits && h != h1 {
          let p = s.prefix + [h, h1]
          let r = allLexicons[s.lex].prefixRange(p, in: s.range)
          if !r.isEmpty { next.append(State(lex: s.lex, range: r, prefix: p, cost: s.cost + editPenalty * 0.8, edits: s.edits + 1, missed: s.missed)) }
        }
      }
      next.reserveCapacity(next.count + beam.count * (options.count + 2))
      for s in beam {
        let lex = allLexicons[s.lex]
        for (c, cost) in options {
          let p = s.prefix + [c]
          let r = lex.prefixRange(p, in: s.range)
          if !r.isEmpty { next.append(State(lex: s.lex, range: r, prefix: p, cost: s.cost + cost, edits: s.edits, missed: s.missed)) }
        }
        guard s.edits < maxEdits else { continue }
        let kids = lex.children(s.prefix, in: s.range)
        // another letter than the touch's key or its neighbours
        let hitVowel = Self.vowels.contains(h)
        for (x, r) in kids where !options.contains(where: { $0.0 == x }) {
          let cost = (hitVowel && Self.vowels.contains(x) ? vowelSubstitutionPenalty : substitutionPenalty) + (n == 0 ? firstTouchPenalty : 0)
          if cost < .infinity { next.append(State(lex: s.lex, range: r, prefix: s.prefix + [x], cost: s.cost + cost, edits: s.edits + 1, missed: s.missed)) }
        }
        // this touch was a mistake: skip it
        next.append(State(lex: s.lex, range: s.range, prefix: s.prefix, cost: s.cost + editPenalty + (n == 0 ? firstTouchPenalty : 0), edits: s.edits + 1, missed: s.missed))
        // a letter was missed before this touch
        if s.prefix.count >= 1 {
          for (x, xr) in kids {
            let p = s.prefix + [x, h]
            let r = lex.prefixRange(p, in: xr)
            // a doubled letter typed once ("helo", "tomorow") is the commonest miss, so it costs half
            let cost = x == s.prefix.last ? editPenalty * 0.5 : editPenalty
            if !r.isEmpty { next.append(State(lex: s.lex, range: r, prefix: p, cost: s.cost + cost, edits: s.edits + 1, missed: s.missed | 1 << UInt64(n))) }
          }
        }
      }
      next.sort { $0.cost < $1.cost }
      // one state per (lexicon, prefix), the cheapest, and `beamWidth` of them per lexicon: one beam for all
      // halved each language's share with a second one on (RealTypoEval's English misspellings typed with
      // Spanish on: 88.5% fixed at 24 a lexicon, 89.3% at 48)
      var seen = Set<[UInt8]>(), kept: [State] = [], perLexicon = [Int](repeating: 0, count: allLexicons.count)
      for s in next where perLexicon[s.lex] < beamWidth {
        if seen.insert([UInt8(s.lex)] + s.prefix).inserted { kept.append(s); perLexicon[s.lex] += 1 }
      }
      beams.append(kept)
    }
    memoLock.lock()
    searchMemo = (keys, beams, tuning, ids, plexID, personalKnownVersion)
    memoLock.unlock()
    return beams[letters.count]
  }

  /// The letters a touch may have meant with their spatial costs: the hit key free, neighbours by distance.
  func letterOptions(_ hit: UInt8, _ point: CGPoint?, unit: Double) -> [(UInt8, Double)] {
    guard let p = point else { return [(hit, 0)] }
    var out: [(UInt8, Double)] = [(hit, 0)]
    let hd = centers[Int(hit)].map { Double(hypot($0.x - p.x, $0.y - p.y)) } ?? 0
    for b in UInt8(97)...UInt8(122) where b != hit {
      guard let c = centers[Int(b)] else { continue }
      let d = Double(hypot(c.x - p.x, c.y - p.y))
      guard d < neighbourCutoff * unit else { continue }
      // relative to the hit key, so a touch on a key's edge makes its neighbour nearly as likely
      let cost = 0.5 * (pow(d / (touchStd * unit), 2) - pow(hd / (touchStd * unit), 2))
      out.append((b, max(neighbourFloor, cost)))
    }
    return out
  }

  func topFrequencies(_ lex: Lexicon, _ range: Range<Int>, _ n: Int, scanLimit: Int = 4000) -> [(Int, Int)] {
    var best: [(Int, Int)] = []
    for i in range.prefix(scanLimit) {
      let f = lex.frequency(i)
      guard f > 0, best.count < n || f > best[best.count - 1].1 else { continue }
      best.append((i, f))
      best.sort { $0.1 > $1.1 }
      if best.count > n { best.removeLast() }
    }
    return best
  }

  /// "Helo" -> "Hello", "HELO" -> "HELLO"; a proper noun or acronym in the lexicon keeps its own capitals.
  public static func applyCase(of typed: String, to word: String) -> String {
    if Lexicon.isPlain(typed) { return word }
    guard let first = typed.first else { return word }
    if typed.count >= 2, typed == typed.uppercased(), typed != typed.lowercased() { return word.uppercased() }
    if first.isUppercase, let w = word.first { return String(w).uppercased() + word.dropFirst() }
    return word
  }
}
