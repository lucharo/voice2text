// Shape-and-location gesture decoding after Kristensson & Zhai's SHARK2 (UIST 2004), with the pruning and
// the two standard deviations of FlorisBoard's StatisticalGlideTypingClassifier (Apache-2.0, fe1241f;
// see ios/THIRD_PARTY_NOTICES.md), itself after Étienne Desticourt's write-up in AnySoftKeyboard PR #1870.
import CoreGraphics
import Foundation

/// Turns a one-finger trace across the letter keys into ranked words.
///
/// Every candidate word has an "ideal" trace through its letters' key centres. A candidate is scored on
/// shape distance (after scaling both traces into a unit box), key-anchored location distance on the keyboard,
/// and how closely the trace approached each interior key in order, with Gaussian likelihoods and a frequency
/// + bigram prior. Candidates are pruned first to words that start near the trace's first point and end near
/// its last, then to those whose ideal trace length and key proximity can still beat the worst kept candidate.
public final class SwipeDecoder: @unchecked Sendable {
  public static let samples = 64
  /// FlorisBoard's 22.08 is for a sum over 200 samples; the sum scales with the sample count.
  static let shapeStd: Double = 22.08 * Double(samples) / 200
  /// In key radii (the smaller key side), as FlorisBoard.
  public var locationStd: Double = 0.5109
  /// Fingers start and stop on the first and last letters more precisely than they pass the middle ones
  /// (SHARK2's observation), so the end points get their own channel, in key radii.
  public var endpointStd: Double = 0.6
  /// Spread (in key radii) for how closely a trace should pass each interior key centre of a word, in order.
  /// Penalises words with extra keys the finger never approached ("spread" for "speed", #204).
  public var keyStd: Double = 1.0
  /// Ideal and actual trace lengths may differ by this many key radii.
  static let lengthThreshold: Double = 8.42
  /// Nats of prior between the rarest suggestible word and the commonest. AOSP's 0-255 frequency is
  /// already logarithmic, so it enters linearly. A stronger prior (10, 15, 20) measured worse on
  /// QualityEval's everyday words, not better: the AOSP counts come from encyclopedic text, so they
  /// under-rate chat words ("hey" 135 against "get" 160) and over-rate "the" against "there" and "time".
  public var frequencyWeight: Double = 5
  /// A swipe is drawn in lowercase: a capitalised entry (a name) is less likely meant, an all-capitals one
  /// (an acronym: "GRU" for "hey") much less. Tuned on QualityEval.
  public var properNounPenalty: Double = 2
  public var acronymPenalty: Double = 4

  public let lexicon: Lexicon
  public let layout: KeyboardLayout
  private let centers: [Character: CGPoint]
  private let radius: Double
  /// Lexicon entries bucketed by (first folded letter, last folded letter): 26 x 26 buckets.
  private(set) var buckets: [[Int32]]
  /// Key centres by folded letter (a-z), for the cheap checks made before a word is read.
  private let keyCentres: [CGPoint?]
  /// For each folded letter, how far a letter that folds to it but has a key of its own (ñ for n on the Spanish
  /// layout) sits from it: an ideal trace through a word's own keys is then at most twice this per such letter
  /// longer or shorter than the trace through its folded key's letters.
  private let foldDrift: [Double]

  public init(lexicon: Lexicon, layout: KeyboardLayout) {
    self.lexicon = lexicon
    self.layout = layout
    var centers: [Character: CGPoint] = [:]
    for k in layout.keys {
      if case .character(let c) = k.action, c.count == 1, let ch = c.first, ch.isLetter { centers[ch] = k.center }
    }
    self.centers = centers
    var keyCentres = [CGPoint?](repeating: nil, count: 26), drift = [Double](repeating: 0, count: 26)
    for (ch, c) in centers {
      guard let b = Lexicon.fold(String(ch)).first else { continue }
      if String(ch) == String(UnicodeScalar(b)) { keyCentres[Int(b - 97)] = c }
    }
    for (ch, c) in centers {
      guard let b = Lexicon.fold(String(ch)).first, String(ch) != String(UnicodeScalar(b)), let base = keyCentres[Int(b - 97)] else { continue }
      drift[Int(b - 97)] = max(drift[Int(b - 97)], Double(hypot(c.x - base.x, c.y - base.y)))
    }
    self.keyCentres = keyCentres
    self.foldDrift = drift
    self.radius = Double(min(layout.unitWidth, layout.metrics.keyHeight))
    var b = [[Int32]](repeating: [], count: 26 * 26)
    for i in 0..<lexicon.count where lexicon.frequency(i) > 0 {
      let (f, l, n) = lexicon.withKey(i) { k in (k.first ?? 0, k.last ?? 0, k.count) }
      guard n >= 2, (97...122).contains(f), (97...122).contains(l) else { continue }
      b[Int(f - 97) * 26 + Int(l - 97)].append(Int32(i))
    }
    self.buckets = b
  }

  public struct Candidate: Equatable, Sendable {
    public let word: String
    public let score: Double
  }

  /// Ranked words for a trace in keyboard coordinates, best first. `bonus` adds nats to entries the context
  /// makes likelier (the words that often follow the previous one).
  public func decode(_ trace: [CGPoint], limit: Int = 5, bonus: [Int: Double] = [:]) -> [Candidate] {
    guard trace.count >= 2 else { return [] }
    let q = Query(trace)
    let userLength = q.length
    let letterDist2 = minLetterDist2(to: q.user)
    let starts = nearestLetters(to: trace[0], 2), ends = nearestLetters(to: trace[trace.count - 1], 2)
    var best: [Candidate] = []
    let keep = limit * 2  // room for case variants ("us", "US") collapsed below
    // the most a case penalty can add to a score: nothing unless one is tuned below zero
    let caseBonus = max(0, -min(properNounPenalty, acronymPenalty))
    let invKeyVar2 = keyStd > 0 ? -0.5 / pow(keyStd * radius, 2) : 0
    for s in starts {
      for e in ends {
        for id in buckets[Int(s - 97) * 26 + Int(e - 97)] {
          let i = Int(id)
          // before reading the word: the trace through its folded letters' keys gives its length to within the
          // drift of letters with keys of their own, its first and last keys, and a lower bound on its interior
          // keys' distance to the trace; the score can only fall from the part those give, so a word that cannot
          // pass the length check or beat the last kept is skipped
          guard let (keyLength, drift, first, last, interiorDist2) = keyPath(i, letterDist2: letterDist2) else { continue }
          if abs(keyLength - userLength) >= Self.lengthThreshold * radius + drift { continue }
          let lFreq = frequencyWeight * (Double(lexicon.frequency(i)) / 255 - 1)
          if best.count >= keep {
            let d0 = max(0, Double(hypot(first.x - trace[0].x, first.y - trace[0].y)) - drift)
            let d1 = max(0, Double(hypot(last.x - trace[trace.count - 1].x, last.y - trace[trace.count - 1].y)) - drift)
            let lKeysBound = invKeyVar2 * interiorDist2
            let bound = -0.5 * (pow(d0 / (endpointStd * radius), 2) + pow(d1 / (endpointStd * radius), 2)) + lKeysBound + lFreq + caseBonus + (bonus[i] ?? 0)
            if bound <= best[best.count - 1].score { continue }
          }
          guard let (word, score) = score(i, q, bonus: bonus) else { continue }
          if best.count < keep || score > best[best.count - 1].score {
            let at = best.firstIndex { $0.score < score } ?? best.count
            best.insert(Candidate(word: word, score: score), at: at)
            if best.count > keep { best.removeLast() }
          }
        }
      }
    }
    var seen = Set<String>()
    return Array(best.filter { seen.insert($0.word.lowercased()).inserted }.prefix(limit))
  }

  /// A trace as `score` compares it: resampled, normalised and its length.
  struct Query {
    let trace: [CGPoint], user: [CGPoint], userNorm: [CGPoint], length: Double
    init(_ trace: [CGPoint]) {
      self.trace = trace
      user = SwipeDecoder.resample(trace, SwipeDecoder.samples)
      userNorm = SwipeDecoder.normalise(user)
      length = SwipeDecoder.length(trace)
    }
  }

  /// Lower bound on each folded letter's squared distance to `user`, reduced by `foldDrift` so it also
  /// lower-bounds any accented key (like `ñ` on the Spanish layout) that folds to that letter.
  private func minLetterDist2(to user: [CGPoint]) -> [Double] {
    var dist2 = [Double](repeating: 0, count: 26)
    for idx in 0..<26 {
      guard let c = keyCentres[idx] else { continue }
      var best = Double.infinity
      for u in user {
        let dx = Double(c.x - u.x), dy = Double(c.y - u.y)
        let d2 = dx * dx + dy * dy
        if d2 < best { best = d2 }
      }
      let drift = foldDrift[idx]
      if drift > 0 {
        let d = max(0.0, best.squareRoot() - drift)
        dist2[idx] = d * d
      } else {
        dist2[idx] = best
      }
    }
    return dist2
  }

  /// Entry `i`'s word and score for the trace in `q`; nil when its ideal trace's length is too far off.
  func score(_ i: Int, _ q: Query, bonus: [Int: Double]) -> (word: String, score: Double)? {
    let trace = q.trace
    let word = lexicon.word(i)
    guard let ideal = idealPoints(word), abs(Self.length(ideal) - q.length) < Self.lengthThreshold * radius else { return nil }
    let resampled = Self.resample(ideal, Self.samples)
    let shape = Self.shapeDistance(Self.normalise(resampled), q.userNorm)
    let location: Double
    let lKeys: Double
    if ideal.count >= 3 {
      let aligned = Self.keyAlignedLocation(ideal, q.user)
      location = aligned.location
      let sigma = keyStd * radius
      lKeys = keyStd > 0 ? -0.5 * aligned.sumDist2 / (sigma * sigma) : 0
    } else {
      location = Self.locationDistance(resampled, q.user)
      lKeys = 0
    }
    // log Gaussian likelihoods (the shared constants drop out of the ranking)
    let lShape = -0.5 * pow(shape / Self.shapeStd, 2)
    let lLoc = -0.5 * pow(location / (locationStd * radius), 2)
    let dStart = Double(hypot(ideal[0].x - trace[0].x, ideal[0].y - trace[0].y))
    let dEnd = Double(hypot(ideal[ideal.count - 1].x - trace[trace.count - 1].x, ideal[ideal.count - 1].y - trace[trace.count - 1].y))
    let lEnds = -0.5 * (pow(dStart / (endpointStd * radius), 2) + pow(dEnd / (endpointStd * radius), 2))
    let lFreq = frequencyWeight * (Double(lexicon.frequency(i)) / 255 - 1)
    return (word, lShape + lLoc + lEnds + lKeys + lFreq - casePenalty(word) + (bonus[i] ?? 0))
  }

  /// The trace through entry `i`'s folded letters' keys, repeats collapsed: its length, how far a trace through the
  /// word's own keys can differ from it (in length, and at each end), its first and last key centres, and a lower
  /// bound on the sum of squared distances from its interior keys to the user trace. Nil when a letter has no key.
  func keyPath(_ i: Int, letterDist2: [Double]) -> (length: Double, drift: Double, first: CGPoint, last: CGPoint, interiorDist2: Double)? {
    lexicon.withKey(i) { k -> (Double, Double, CGPoint, CGPoint, Double)? in
      var length = 0.0, drift = 0.0, endDrift = 0.0
      var first: CGPoint?, prev: CGPoint?
      var prevByte: UInt8 = 0, unique = 0, lastDist2 = 0.0, interiorDist2 = 0.0
      for b in k {
        guard (97...122).contains(b), let c = keyCentres[Int(b - 97)] else { return nil }
        let idx = Int(b - 97)
        let d = foldDrift[idx]
        drift += 2 * d
        endDrift = max(endDrift, d)
        if let p = prev { length += Double(hypot(c.x - p.x, c.y - p.y)) } else { first = c }
        prev = c
        if b != prevByte {
          unique += 1
          if unique >= 3 { interiorDist2 += lastDist2 }
          lastDist2 = letterDist2[idx]
          prevByte = b
        }
      }
      guard let f = first, let l = prev else { return nil }
      return (length, max(drift, endDrift), f, l, interiorDist2)
    }
  }

  func casePenalty(_ word: String) -> Double {
    switch EntryCase(word) {
    case .lower: 0
    case .name: properNounPenalty
    case .acronym: acronymPenalty
    }
  }

  /// The ideal trace through a word's keys, with repeated letters collapsed. Letters with no key of their own
  /// (é on the English layout) use their base letter's key.
  func idealPoints(_ word: String) -> [CGPoint]? {
    var pts: [CGPoint] = []
    for ch in word.lowercased() {
      let p = centers[ch] ?? String(ch).decomposedStringWithCanonicalMapping.unicodeScalars.first.flatMap { centers[Character($0)] }
      guard let p else {
        if ch == "'" || ch == "-" { continue }
        return nil
      }
      if pts.last != p { pts.append(p) }
    }
    return pts.count >= 1 ? pts : nil
  }

  func nearestLetters(to p: CGPoint, _ n: Int) -> [UInt8] {
    var d: [(UInt8, CGFloat)] = []
    for (ch, c) in centers {
      guard let b = Lexicon.fold(String(ch)).first else { continue }
      d.append((b, hypot(c.x - p.x, c.y - p.y)))
    }
    d.sort { $0.1 < $1.1 }
    var out: [UInt8] = []
    for (b, _) in d where !out.contains(b) {
      out.append(b)
      if out.count == n { break }
    }
    return out
  }

  // MARK: geometry

  static func length(_ pts: [CGPoint]) -> Double {
    var l = 0.0
    for i in 1..<max(1, pts.count) { l += Double(hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)) }
    return l
  }

  /// `n` points evenly spaced along the polyline.
  static func resample(_ pts: [CGPoint], _ n: Int) -> [CGPoint] {
    let total = length(pts)
    guard pts.count > 1, total > 0 else { return Array(repeating: pts[0], count: n) }
    let step = total / Double(n - 1)
    var out = [pts[0]]
    out.reserveCapacity(n)
    var carried = 0.0
    for i in 1..<pts.count {
      let a = pts[i - 1], b = pts[i]
      let seg = Double(hypot(b.x - a.x, b.y - a.y))
      guard seg > 0 else { continue }
      var t = step - carried
      while t <= seg + 1e-9, out.count < n {
        let f = CGFloat(t / seg)
        out.append(CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f))
        t += step
      }
      carried = seg - (t - step)
    }
    while out.count < n { out.append(pts[pts.count - 1]) }
    return out
  }

  /// Scales into a box whose longest side is 1, centred on the origin.
  static func normalise(_ pts: [CGPoint]) -> [CGPoint] {
    var minX = CGFloat.infinity, minY = CGFloat.infinity, maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
    for p in pts { minX = min(minX, p.x); maxX = max(maxX, p.x); minY = min(minY, p.y); maxY = max(maxY, p.y) }
    let side = max(maxX - minX, maxY - minY, 0.00001)
    let cx = (minX + maxX) / 2, cy = (minY + maxY) / 2
    return pts.map { CGPoint(x: ($0.x - cx) / side, y: ($0.y - cy) / side) }
  }

  /// Sum of point-to-point distances between two normalised traces.
  static func shapeDistance(_ a: [CGPoint], _ b: [CGPoint]) -> Double {
    var d = 0.0
    for i in 0..<min(a.count, b.count) { d += Double(hypot(a[i].x - b[i].x, a[i].y - b[i].y)) }
    return d
  }

  /// Mean half-L1 distance between two traces in points.
  static func locationDistance(_ a: [CGPoint], _ b: [CGPoint]) -> Double {
    var d = 0.0
    for i in 0..<min(a.count, b.count) { d += Double(abs(a[i].x - b[i].x) + abs(a[i].y - b[i].y)) }
    return d / Double(a.count) / 2
  }

  /// Finds non-decreasing sample indices for the interior keys of `ideal` (with endpoints fixed at `0` and
  /// `user.count - 1`) that minimise the sum of squared distances from each interior key centre to its matched
  /// trace sample, then returns the mean half-L1 location distance to the ideal aligned between those anchors
  /// together with that minimum squared-distance sum.
  static func keyAlignedLocation(_ ideal: [CGPoint], _ user: [CGPoint]) -> (location: Double, sumDist2: Double) {
    let m = ideal.count, n = user.count
    guard m >= 3, n >= 2 else { return (locationDistance(ideal, user), 0) }
    return withUnsafeTemporaryAllocation(of: Double.self, capacity: 2 * n) { dp in
      withUnsafeTemporaryAllocation(of: Int.self, capacity: max(1, (m - 3) * n) + m) { idxBuf in
        let backCount = max(0, m - 3) * n
        var prevOff = 0, currOff = n
        let p1 = ideal[1]
        for k in 0..<n {
          let dx = Double(p1.x - user[k].x), dy = Double(p1.y - user[k].y)
          dp[k] = dx * dx + dy * dy
        }
        if m > 3 {
          for j in 2..<(m - 1) {
            let pj = ideal[j]
            let rowOffset = (j - 2) * n
            var runVal = Double.infinity, runIdx = 0
            for k in 0..<n {
              let v = dp[prevOff + k]
              if v < runVal { runVal = v; runIdx = k }
              let dx = Double(pj.x - user[k].x), dy = Double(pj.y - user[k].y)
              dp[currOff + k] = dx * dx + dy * dy + runVal
              idxBuf[rowOffset + k] = runIdx
            }
            swap(&prevOff, &currOff)
          }
        }
        var bestLast = 0, sumDist2 = dp[prevOff]
        for k in 1..<n {
          let v = dp[prevOff + k]
          if v < sumDist2 { sumDist2 = v; bestLast = k }
        }
        let anchorOff = backCount
        idxBuf[anchorOff] = 0
        idxBuf[anchorOff + m - 1] = n - 1
        idxBuf[anchorOff + m - 2] = bestLast
        if m > 3 {
          for j in stride(from: m - 3, through: 1, by: -1) {
            idxBuf[anchorOff + j] = idxBuf[(j - 1) * n + idxBuf[anchorOff + j + 1]]
          }
        }
        var locSum = 0.0
        var seg = 0
        for k in 0..<n {
          while seg + 1 < m - 1 && idxBuf[anchorOff + seg + 1] < k { seg += 1 }
          while seg + 1 < m - 1 && idxBuf[anchorOff + seg + 1] == k && idxBuf[anchorOff + seg] == k { seg += 1 }
          let k0 = idxBuf[anchorOff + seg], k1 = idxBuf[anchorOff + seg + 1]
          let ax: CGFloat, ay: CGFloat
          if k1 > k0 {
            let f = CGFloat(k - k0) / CGFloat(k1 - k0)
            ax = ideal[seg].x + (ideal[seg + 1].x - ideal[seg].x) * f
            ay = ideal[seg].y + (ideal[seg + 1].y - ideal[seg].y) * f
          } else {
            ax = ideal[seg].x
            ay = ideal[seg].y
          }
          locSum += Double(abs(ax - user[k].x) + abs(ay - user[k].y))
        }
        return (locSum / Double(n) / 2, sumDist2)
      }
    }
  }
}

/// One decoder per suggestion language, merged into the words a swipe types and offers.
public struct MultiSwipeDecoder: Sendable {
  public let decoders: [SwipeDecoder]
  public var languagePrior = LanguagePrior()
  /// Nats per nat of bigram lift: how much the previous word can promote the words that often follow it.
  /// 1 is the lift taken at face value; on QualityEval it beat 0.5 on Spanish sentences, and 2 on both.
  public var bigramWeight: Double = 1
  /// Alternatives scoring more than this many nats below the best word are not offered. On QualityEval, 3
  /// keeps junk alternatives at ~31% without hurting bar top-4 recall.
  public var alternativeMargin: Double = 3
  /// Optional personal word-pair counts (#191) to promote the user's likely next words during swipes.
  public var personal: PersonalLanguageModel?
  public var personalBigramPrior: Double = 5.0
  public var personalContextWeight: Double = 0.5
  public var personalContextCap: Double = 3.0
  public init(_ decoders: [SwipeDecoder]) { self.decoders = decoders }

  /// Ranked words for a trace, best first, one spelling per word. `context` is the text before the cursor.
  /// Each language's words carry that language's prior, so a Spanish word does not take an English swipe
  /// unless the sentence is Spanish, and the words that often follow the previous one are promoted.
  public func decode(_ trace: [CGPoint], context: String = "", limit: Int = 4) -> [String] {
    decodeScored(trace, context: context, limit: limit).map(\.word)
  }

  /// `decode`'s words with their scores (nats, higher is better), for the keyboard's debug log.
  public func decodeScored(_ trace: [CGPoint], context: String = "", limit: Int = 4) -> [SwipeDecoder.Candidate] {
    decodeScored(trace, context: TypingContext(before: context), limit: limit)
  }

  /// The same with the words before the swipe as the keyboard reads them: `TypingEngine.context`, which leaves out
  /// a word still being typed (the swipe ends it, so it is not yet a word the swipe follows) and keeps a swiped
  /// word, which has no space after it until the next word starts. A typing log had "E" left from a mistyped word
  /// when a swipe for "leaving" began: read as the word before, it made Spanish the likelier language, every
  /// English word paid `LanguagePrior.cap`, and the Spanish "kirchhoff" won.
  public func decodeScored(_ trace: [CGPoint], context ctx: TypingContext, limit: Int = 4) -> [SwipeDecoder.Candidate] {
    let priors = languagePrior.priors(decoders.map(\.lexicon), primary: decoders.first?.layout.language.rawValue, context: ctx)
    let pf = personal?.followers(of: ctx.previous, sentenceStart: ctx.sentenceStart)
    let merged = zip(decoders, priors).flatMap { d, p in
      var bonus = ctx.followerBonus(in: d.lexicon, weight: bigramWeight)
      if let model = personal, let pf, pf.total > 0, personalContextWeight > 0, personalContextCap > 0 {
        let total = model.totalWords
        for (key, pairCount) in pf.counts where pairCount > 0 {
          guard let entry = d.lexicon.entry(of: key) else { continue }
          let pCond = Double(pairCount) / (Double(pf.total) + max(0.01, personalBigramPrior))
          let pMarg = max(Double(model.unigramCount(key)) / Double(total + 50), 1e-4)
          let pBonus = min(personalContextCap, personalContextWeight * max(0, log(pCond / pMarg)))
          if pBonus > (bonus[entry] ?? 0) { bonus[entry] = pBonus }
        }
      }
      return d.decode(trace, limit: limit, bonus: bonus).map { SwipeDecoder.Candidate(word: $0.word, score: $0.score + p) }
    }.sorted { $0.score > $1.score }
    // alternatives far behind the best are noise ("gift", "fount", "glint" under "going"): leave them out
    let floor = (merged.first?.score ?? 0) - alternativeMargin
    var seen = Set<String>()
    return Array(merged.filter { $0.score >= floor && seen.insert($0.word.lowercased()).inserted }.prefix(limit))
  }
}
