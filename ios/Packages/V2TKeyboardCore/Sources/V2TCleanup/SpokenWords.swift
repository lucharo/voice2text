// Chunking, the length guard and the casual-mode word guard, ported from v2t/backends.py (`chunk_text`,
// `within_length_guard`, `sounds_alike`, `keep_spoken_words`). golden.json, written by
// ios/tools/cleanup_golden.py from the Python, pins every output; see backends.py for the measurements
// behind each constant.

/// Long dictations go through the model in sentence-aligned chunks of about this many words.
public let chunkWords = 120

/// A chunk whose cleaned word count falls outside (low, high) of the raw chunk's is replaced by the raw.
public func lengthGuard(_ mode: CleanupMode) -> (low: Double, high: Double) {
  switch mode {
  case .strict: (0.6, 1.3)
  case .casual: (0.75, 1.3)
  }
}

private let sentenceEnds: Set<Unicode.Scalar> = [".", "!", "?", "…"]

/// `re.split(r"(?<=[.!?…])\s+", text)`.
private func splitSentences(_ text: PyStr) -> [PyStr] {
  var parts: [PyStr] = [], start = 0, i = 0
  while i < text.count {
    if Py.isSpace(text[i]) && i > 0 && sentenceEnds.contains(text[i - 1]) {
      var end = i
      while end < text.count && Py.isSpace(text[end]) { end += 1 }
      parts.append(Array(text[start..<i]))
      (start, i) = (end, end)
    } else {
      i += 1
    }
  }
  parts.append(Array(text[start...]))
  return parts
}

/// Split on sentence ends into chunks of at most ~maxWords words; a single sentence longer than that is
/// split on word boundaries instead.
public func chunkText(_ text: String, maxWords: Int = chunkWords) -> [String] {
  var chunks: [String] = [], current: [String] = []
  var count = 0
  for sentence in splitSentences(Py.strip(text.py)) {
    let words = Py.split(sentence).map { String(py: $0) }
    if words.isEmpty { continue }
    if words.count > maxWords {
      if !current.isEmpty {
        chunks.append(current.joined(separator: " "))
        (current, count) = ([], 0)
      }
      for start in stride(from: 0, to: words.count, by: maxWords) {
        chunks.append(words[start..<min(start + maxWords, words.count)].joined(separator: " "))
      }
      continue
    }
    if count + words.count > maxWords && !current.isEmpty {
      chunks.append(current.joined(separator: " "))
      (current, count) = ([], 0)
    }
    current.append(String(py: Py.strip(sentence)))
    count += words.count
  }
  if !current.isEmpty { chunks.append(current.joined(separator: " ")) }
  return chunks
}

/// With `disfluencies` the casual floor counts the letters of words that carry content, at half the raw's: a
/// cleanup may drop restarts and retractions, and join spoken words into one ("get user profile" ->
/// "getUserProfile"); numbers, units, fillers and spoken symbols count on neither side.
let disfluentFloor = 0.5

/// Letters in the words of `text` that are not numbers, units, fillers, filler phrases or spoken symbols; digits, apostrophes
/// and underscores do not count ("report2026.csv" has the letters of "report", "csv").
func contentLetters(_ text: String) -> Int {
  withoutFillers(Py.split(text.py).map { bare($0) }.filter { !$0.isEmpty }).reduce(0) { total, b in
    let skip =
      numberWords.contains(b) || slangUnits.contains(b) || writtenUnits.contains(b)
      || casualDroppable.contains(b) || spokenSymbols.contains(b)
    return total + (skip ? 0 : b.filter { !Py.isDigit($0) && $0 != "'" && $0 != "_" }.count)
  }
}

/// Whether the cleaned text kept a plausible share of the raw words for `mode`.
public func withinLengthGuard(raw: String, clean: String, mode: CleanupMode, disfluencies: Bool = false) -> Bool {
  var (low, high) = lengthGuard(mode)
  if disfluencies && mode == .casual {
    if Double(contentLetters(clean)) < disfluentFloor * Double(contentLetters(raw)) { return false }
    low = 0
  }
  let rawWords = Py.split(raw.py).count
  let cleanWords = Py.split(clean.py).count
  if rawWords == 0 { return cleanWords == 0 }
  // casual cleanup may drop fillers and immediate repeats, so they do not count towards the floor (#129);
  // the ceiling counts every word
  let floorWords = mode == .casual ? rawWords - droppableWords(raw) : rawWords
  return low * Double(floorWords) <= Double(cleanWords) && Double(cleanWords) <= high * Double(rawWords)
}

/// How many words casual cleanup may drop: fillers, and a word said again right after itself, the same ones
/// keepSpokenWords lets it leave out. Mirrors backends.droppable_words.
func droppableWords(_ text: String) -> Int {
  let words = Py.split(text.py).map { bare($0) }
  return words.indices.filter { i in
    casualDroppable.contains(words[i]) || (i > 0 && words[i] == words[i - 1] && !words[i].isEmpty)
  }.count
}

/// Fillers casual cleanup may drop.
let casualDroppable: Set<PyStr> = Set(["um", "uh", "erm", "er", "uhm", "hmm", "mm", "ah"].map(\.py))

// What casual cleanup may also leave out with `disfluencies` (#253), as backends.py's FILLER_PHRASES,
// FILLER_KEPT_AFTER, CORRECTION_CUES and the sets after them; the order of each list matters as it does there.
let fillerPhrases: [[PyStr]] = (["ah", "er", "erm", "hmm", "mm", "uh", "uhm", "um"].map { [$0] }
  + [["like"], ["you", "know"], ["i", "mean"], ["kind", "of"], ["sort", "of"]]).map { $0.map(\.py) }
private func words(_ text: String) -> Set<PyStr> { Set(text.split(separator: " ").map { String($0).py }) }
private let kindOfKeptAfter = words("a the this that what which any some every no one same")
/// A filler phrase after one of these words carries meaning, so it stays ("looks like rain", "do you know if").
let fillerKeptAfter: [[PyStr]: Set<PyStr>] = [
  ["like".py]: words(
    "look looks looked looking sound sounds sounded feel feels felt seem seems seemed would i'd "
      + "you'd we'd they'd he'd she'd i you we they really more less just much something anything "
      + "nothing exactly kind sort be don't doesn't didn't dont doesnt didnt do does did to will won't "
      + "wouldn't"),
  ["you".py, "know".py]: words("do does did don't didn't dont didnt if will would could can should might may"),
  ["i".py, "mean".py]: words("what do does did"),
  ["kind".py, "of".py]: kindOfKeptAfter,
  ["sort".py, "of".py]: kindOfKeptAfter,
]
let correctionCues: [[PyStr]] = [
  ["wait", "no"], ["no", "wait"], ["no", "sorry"], ["actually", "no"], ["sorry"], ["i", "mean"],
  ["scratch", "that"], ["or", "rather"], ["make", "that"], ["make", "it"], ["correction"], ["wait"], ["no"],
].map { $0.map(\.py) }
/// Cues that correct on their own; the others correct only beside punctuation.
let strongCues: Set<[PyStr]> = Set(
  [["wait", "no"], ["no", "wait"], ["no", "sorry"], ["actually", "no"], ["scratch", "that"], ["or", "rather"]]
    .map { $0.map(\.py) })
let pronouns = words("i we you they he she it")
let restartWords = 6
let restartOpeningWords = 4
/// A restart that is not said again whole must break off on a word that cannot end a clause, or be a question
/// opener and its subject ("can you | could you"), so "I did it, | I regret it" is a clause, not a false start.
let brokenOff = words("to the a an of for with at in on and but or if my your our their gonna wanna")
let questionOpeners = words("can could would will do does did should shall may might are is was were have has")
/// Filler phrases that are fillers only at a pause, with punctuation before or after them.
let pausedFillers: Set<[PyStr]> = [["i".py, "mean".py]]
/// ... and ones that open a sentence as a verb unless a pause follows ("You know my address").
let openingVerbs: Set<[PyStr]> = [["you".py, "know".py]]
let retractedWords = 15
let retractedWeak = 2
let cardinals = words(
  "zero oh one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen "
    + "sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred "
    + "thousand million billion")
let symbolFor: [PyStr: Unicode.Scalar] = [
  "at".py: "@", "dot".py: ".", "slash".py: "/", "dash".py: "-", "hyphen".py: "-", "underscore".py: "_",
  "colon".py: ":", "backslash".py: "\\",
]
let spokenSymbols = Set(symbolFor.keys)
private let symbolChars = Set(symbolFor.values)
/// A slang unit, and what its amount must show when the unit goes ("forty bucks" -> "$40").
let unitShown: [PyStr: [PyStr]] = [
  "bucks".py: ["$".py], "buck".py: ["$".py], "quid".py: ["£".py], "grand".py: ["000".py, "k".py],
  "k".py: ["000".py, "k".py], "megs".py: ["mb".py], "meg".py: ["mb".py], "gigs".py: ["gb".py], "gig".py: ["gb".py],
]
let slangUnits = Set(unitShown.keys)
let writtenUnits = words("k m bn mb gb kb tb")

/// The phrases `words` is made of, back to back, or nil.
func phrasesOnly(_ words: [PyStr], _ phrases: [[PyStr]]) -> [[PyStr]]? {
  var found: [[PyStr]] = [], i = 0
  while i < words.count {
    guard let p = phrases.first(where: { i + $0.count <= words.count && Array(words[i..<i + $0.count]) == $0 })
    else { return nil }
    found.append(p)
    i += p.count
  }
  return found.isEmpty ? nil : found
}

/// `words` with every filler phrase taken out ("get you know" -> "get").
func withoutFillers(_ words: [PyStr]) -> [PyStr] {
  var out: [PyStr] = [], i = 0
  while i < words.count {
    if let p = fillerPhrases.first(where: { i + $0.count <= words.count && Array(words[i..<i + $0.count]) == $0 }) {
      i += p.count
    } else {
      out.append(words[i])
      i += 1
    }
  }
  return out
}

/// Where the first correction cue at or after `start` ends in `words`, or nil; a weak cue counts only beside
/// a word that carries punctuation (`marks`).
func findCue(_ words: [PyStr], _ marks: [Bool], start: Int = 1) -> (start: Int, end: Int, cue: [PyStr])? {
  guard start < words.count else { return nil }
  for i in start..<words.count {
    for cue in correctionCues {
      let end = i + cue.count
      if end <= words.count && Array(words[i..<end]) == cue && (strongCues.contains(cue) || marks[i - 1] || marks[end - 1]) {
        return (i, end, cue)
      }
    }
  }
  return nil
}

func isAmount(_ word: PyStr) -> Bool { word.contains(where: Py.isDigit) || cardinals.contains(word) }

/// Whether `correction`, said after `cue`, corrects `retracted`, said before it (backends.corrects).
func corrects(_ retracted: [PyStr], _ correction: [PyStr], _ cue: [PyStr]) -> Bool {
  if strongCues.contains(cue) { return true }
  let said = withoutFillers(retracted), then = withoutFillers(correction)
  guard let first = said.first, let next = then.first, said.count <= retractedWeak else { return false }
  return (first == next && !pronouns.contains(first)) || (said.contains(where: isAmount) && isAmount(next))
}

/// Whether the words w[i1..<i2], dropped whole, are a filler phrase, a restart or a retraction
/// (backends.disfluent_stretch).
func disfluentStretch(_ w: [PyStr], _ i1: Int, _ i2: Int, _ marks: [Bool], _ ends: [Bool]) -> Bool {
  let n = i2 - i1
  let stretch = Array(w[i1..<i2])
  if stretch.isEmpty || stretch.contains(where: \.isEmpty) { return false }
  if let phrases = phrasesOnly(stretch, fillerPhrases) {
    var at = i1
    for p in phrases {
      if at > 0, let kept = fillerKeptAfter[p], kept.contains(w[at - 1]) { return false }
      if pausedFillers.contains(p) && !((at > 0 && marks[at - 1]) || marks[at + p.count - 1]) { return false }
      if openingVerbs.contains(p) && (at == 0 || ends[at - 1]) && !marks[at + p.count - 1] { return false }
      at += p.count
    }
    return true
  }
  if n <= restartWords {
    for k in 0...min(n, i1) {
      let (a, b) = (i1 - k, i2 - k)
      if Array(w[a..<i1]) != Array(w[b..<i2]) || ends[a..<b].contains(true) { continue }
      let core = withoutFillers(Array(w[a..<b])), after = withoutFillers(Array(w[b...]))
      let broken =
        core.count <= restartOpeningWords && !core.isEmpty
        && (brokenOff.contains(core[core.count - 1])
          || (core.count == 2 && questionOpeners.contains(core[0]) && pronouns.contains(core[1])))
      if !core.isEmpty
        && (Array(after.prefix(core.count)) == core
          || (broken && Array(after.prefix(1)) == Array(core.prefix(1)))
          || (broken && core.count >= 2
            && Array(after.dropFirst().prefix(core.count - 1)) == Array(core.dropFirst()))
          || (core.count == 1 && pronouns.contains(core[0]) && after.first.map(pronouns.contains) == true))
      {
        return true
      }
    }
  }
  guard n <= retractedWords, let found = findCue(stretch, Array(marks[i1..<i2])), found.end == n else { return false }
  return corrects(Array(stretch[..<found.start]), Array(w[i2..<min(i2 + retractedWords, w.count)]), found.cue)
}

/// The symbol characters written in a token, leaving out the punctuation that ends it.
func symbols(_ token: PyStr) -> [Unicode.Scalar] {
  stripTrailing(token).filter { symbolChars.contains($0) }
}

func stripTrailing(_ token: PyStr) -> PyStr {
  Py.trailingRun(token, of: trailingMarks).map { Array(token[..<$0.start]) } ?? token
}

/// Whether a written token looks like a name or code rather than an ordinary word (backends._code_like).
func codeLike(_ token: PyStr) -> Bool {
  let t = stripTrailing(token)
  return t.contains(where: symbolChars.contains) || t.dropFirst().contains(where: Py.isUpper)
    || (t.contains(where: Py.isDigit) && t.contains { Py.isUpper($0) || Py.isLower($0) })
}

/// A token as compared for joining: lowercase, straight apostrophes, no ending punctuation.
private func writtenForm(_ token: PyStr) -> PyStr {
  Py.lower(stripTrailing(token)).map { $0 == "’" ? "'" : $0 }
}

private enum JoinStep { case char(Unicode.Scalar), apostrophe, joiner }

/// Whether `written` is the raw tokens `spoken` joined up, each spoken symbol written as its symbol in its
/// place; between two words said apart only a hyphen or an underscore may be added, and an apostrophe said
/// may go but none may be added (backends.spoken_symbols_joined, whose regex this matches step by step).
func spokenSymbolsJoined(_ spoken: [PyStr], _ written: [PyStr]) -> Bool {
  if written.count > spoken.count || written.map({ bare($0) }) == spoken.map({ bare($0) }) { return false }
  // only names and code: a symbol said or written, an inner capital or letters beside digits
  if !spoken.contains(where: { symbolFor[bare($0)] != nil }) && !written.contains(where: codeLike) { return false }
  var steps: [JoinStep] = [], prevWord = false
  for token in spoken {
    if let symbol = symbolFor[bare(token)] {
      steps.append(.char(symbol))
      prevWord = false
      continue
    }
    let piece = writtenForm(token)
    if piece.isEmpty { continue }
    if prevWord { steps.append(.joiner) }
    steps += piece.map { $0 == "'" ? .apostrophe : .char($0) }
    prevWord = true
  }
  let text = written.flatMap(writtenForm)
  if text.isEmpty { return false }
  var seen = Set<Int>()  // (step, position) pairs already ruled out
  func match(_ i: Int, _ t: Int) -> Bool {
    if i == steps.count { return t == text.count }
    let key = i * (text.count + 1) + t
    if seen.contains(key) { return false }
    let found: Bool
    switch steps[i] {
    case .char(let c): found = t < text.count && text[t] == c && match(i + 1, t + 1)
    case .apostrophe: found = (t < text.count && text[t] == "'" && match(i + 1, t + 1)) || match(i + 1, t)
    case .joiner: found = (t < text.count && (text[t] == "-" || text[t] == "_") && match(i + 1, t + 1)) || match(i + 1, t)
    }
    if !found { seen.insert(key) }
    return found
  }
  return match(0, 0)
}

/// Whether the cleaned `tokens` show what the slang `unit` stood for (unitShown).
func isUnitShown(_ unit: PyStr, _ tokens: [PyStr]) -> Bool {
  (unitShown[unit] ?? []).contains { mark in
    tokens.contains { unitMark(mark, Py.lower(stripTrailing($0)).filter { $0 != "," }) }
  }
}

private func isASCIIDigit(_ c: Unicode.Scalar) -> Bool { c.value >= 48 && c.value <= 57 }

/// Whether `token` (lowercase, commas and ending punctuation gone) shows `mark` beside a number
/// (backends.unit_mark).
func unitMark(_ mark: PyStr, _ token: PyStr) -> Bool {
  if mark == "$".py || mark == "£".py {
    return token.indices.dropLast().contains { token[$0] == mark[0] && isASCIIDigit(token[$0 + 1]) }
  }
  let n = mark.count
  if mark == "000".py {
    return token.count >= n + 1 && Array(token.suffix(n)) == mark && isASCIIDigit(token[token.count - n - 1])
  }
  return token == mark || (token.count >= n + 1 && Array(token.suffix(n)) == mark && isASCIIDigit(token[token.count - n - 1]))
}

/// Words a number written in digits can stand for ("twenty five percent" -> "25%").
let numberWords: Set<PyStr> = Set(
  ("zero oh one two three four five six seven eight nine ten eleven twelve thirteen fourteen "
    + "fifteen sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty "
    + "ninety hundred thousand million billion trillion point and a percent per cent first second "
    + "third fourth fifth sixth seventh eighth ninth tenth half quarter minus dollars dollar pounds "
    + "pound euros euro cents pence o'clock am pm number").split(separator: " ").map { String($0).py })

private let trailingMarks: Set<Unicode.Scalar> = [".", ",", ";", ":", "!", "?", "…"]
private let endMarks: Set<Unicode.Scalar> = [".", "!", "?", "…"]
private let softLetters: Set<Unicode.Scalar> = ["a", "e", "i", "o", "u", "h", "w", "y", "'"]

/// `_bare`: the token without anything but word characters and apostrophes, lowercased.
func bare(_ token: PyStr) -> PyStr { Py.lower(token.filter { Py.isWord($0) || $0 == "'" }) }

func bare(_ token: String) -> PyStr { bare(token.py) }

func soundsAlike(_ spoken: PyStr, _ written: PyStr) -> Bool {
  func skeleton(_ word: PyStr) -> PyStr {
    let word = bare(word)
    return Array(word.prefix(1)) + word.dropFirst().filter { !softLetters.contains($0) }
  }
  return SequenceMatcher(a: skeleton(spoken), b: skeleton(written)).ratio() >= 0.5
}

/// Whether a dictionary word could be what a misheard word meant ("clock", "clot" -> "Claude"): their first
/// letters and consonants ("clck", "cld") match at least half way by difflib's ratio.
public func soundsAlike(_ spoken: String, _ written: String) -> Bool { soundsAlike(spoken.py, written.py) }

public struct SpokenWordCounts: Equatable, Sendable {
  /// Words the cleanup dropped, put back.
  public var restored = 0
  /// Words the cleanup changed, put back.
  public var reverted = 0
  /// Words the cleanup added, taken out.
  public var removed = 0
  public init(restored: Int = 0, reverted: Int = 0, removed: Int = 0) {
    (self.restored, self.reverted, self.removed) = (restored, reverted, removed)
  }
}

/// `clean` held to the words of `raw`. The two are aligned on bare lowercase words, so punctuation and
/// casing stay as cleaned. A dropped stretch comes back unless it is a filler or an immediate repeat; a
/// changed or added stretch is kept only when each of its words holds a digit or `#`, was said in that
/// stretch or is a dictionary word standing in for a similar-sounding word said there, in order, one for
/// one. Words put back go before the punctuation that ended the cleaned word ahead of them.
///
/// With `disfluencies` (#253) it also lets the cleanup drop a disfluent stretch whole, write a stretch with
/// its spoken symbols joined, drop a slang unit beside a number ("forty bucks" -> "$40") and, where a
/// correction cue falls inside a changed stretch, keep only what follows the cue.
public func keepSpokenWords(
  raw: String, clean: String, vocabulary: [String] = [], disfluencies: Bool = false
) -> (text: String, counts: SpokenWordCounts) {
  let allowed = Set(vocabulary.flatMap { Py.split($0.py) }.map { bare($0) })
  let rawTokens = Py.split(raw.py), cleanTokens = Py.split(clean.py)
  let rawBare = rawTokens.map { bare($0) }
  let marks = rawTokens.map { Py.trailingRun($0, of: trailingMarks) != nil }  // punctuation after the word
  let ends = rawTokens.map { Py.trailingRun($0, of: endMarks) != nil }  // a sentence end after the word
  var out: [PyStr] = []
  var counts = SpokenWordCounts()

  func number(_ token: PyStr) -> Bool { token.contains { Py.isDigit($0) } || token.contains("#") }

  /// A word the cleanup may write: a number in digits or a dictionary word.
  func license(_ token: PyStr) -> Bool { number(token) || allowed.contains(bare(token)) }

  /// With `disfluencies`, whether `token` is a written unit standing for a slang unit said in `spoken`.
  func unitFor(_ token: PyStr, _ spoken: ArraySlice<PyStr>) -> Bool {
    let b = bare(token)
    return disfluencies && writtenUnits.contains(b) && spoken.contains { unitShown[$0]?.contains(b) == true }
  }

  func trailing(_ token: PyStr) -> PyStr? { Py.trailingRun(token, of: trailingMarks)?.run }

  /// Each written word licensed or said in this stretch, at least one licensed, and each word said there
  /// written or a number word unless a dictionary word replaced it.
  func licensed(_ tokens: ArraySlice<PyStr>, _ i1: Int, _ i2: Int) -> Bool {
    let written = Set(tokens.map { bare($0) })
    let spoken = Set(rawBare[i1..<i2])
    let digits = tokens.contains(where: number)
    let unwritten = (i1..<i2).map { rawBare[$0] }.enumerated().compactMap { offset, w -> PyStr? in
      let i = i1 + offset
      let accounted =
        written.contains(w)
        || (digits && numberWords.contains(w))
        || (disfluencies && digits && slangUnits.contains(w) && isUnitShown(w, Array(tokens)) && i > 0
          && (number(rawTokens[i - 1]) || numberWords.contains(rawBare[i - 1])))
        || casualDroppable.contains(w)
        || (i > 0 && rawBare[i - 1] == w)
        || (i == i2 - 1 && i + 1 < rawBare.count && rawBare[i + 1] == w)
      return accounted ? nil : w
    }
    let swapped = tokens.compactMap { t -> (word: PyStr, hasDigit: Bool)? in
      let b = bare(t)
      return allowed.contains(b) && !spoken.contains(b) ? (b, number(t)) : nil
    }

    func pairsUp() -> Bool {
      var said = unwritten.makeIterator()
      var pending = said.next()
      for (word, hasDigit) in swapped {
        if let said_ = pending, soundsAlike(said_, word) {
          pending = said.next()
        } else if !hasDigit {
          return false
        }
      }
      return pending == nil
    }

    return tokens.allSatisfy { license($0) || spoken.contains(bare($0)) || unitFor($0, rawBare[i1..<i2]) }
      && tokens.contains(where: license)
      && pairsUp()
  }

  /// `word` capitalised when the cleaned word it replaces starts a sentence.
  func cased(_ word: PyStr, like: PyStr) -> PyStr {
    guard let l = like.first, Py.isUpper(l), let w = word.first, Py.isLower(w) else { return word }
    return Py.upper(w) + word.dropFirst()
  }

  /// Append `words`, ending with `trailing` unless they carry their own.
  func putBack(_ words: [PyStr], _ trailingMark: PyStr) {
    var words = words
    if !trailingMark.isEmpty && trailing(words[words.count - 1]) == nil {
      words[words.count - 1] += trailingMark
    }
    out.append(contentsOf: words)
  }

  /// Whether raw words i1..<i2 are spoken symbols, each written as its symbol in the cleaned words beside them.
  func symbolWritten(_ i1: Int, _ i2: Int, _ j: Int) -> Bool {
    guard rawBare[i1..<i2].allSatisfy({ symbolFor[$0] != nil }) else { return false }
    let written = rawBare[i1..<i2].map { symbolFor[$0]! }
    // on top of the symbols the raw word beside it already had ("dash -version" -> "--version")
    let afterRaw = i2 < rawTokens.count ? rawTokens[i2] : []
    let beforeRaw = i1 > 0 ? stripTrailing(rawTokens[i1 - 1]) : []
    let leading = Array(afterRaw.prefix { symbolChars.contains($0) })
    let trailingRun = Array(beforeRaw.reversed().prefix { symbolChars.contains($0) }.reversed())
    let after = j < cleanTokens.count ? cleanTokens[j] : []
    let before = j > 0 ? stripTrailing(cleanTokens[j - 1]) : []
    let suffix = trailingRun + written
    return after.starts(with: written + leading)
      || (before.count >= suffix.count && Array(before.suffix(suffix.count)) == suffix)
  }

  /// Whether raw words i1..<i2 are slang units right after a number ("40 bucks"), each shown in `shownIn`,
  /// the cleaned words that stand for them ("$40", "256 MB").
  func slangUnit(_ i1: Int, _ i2: Int, _ shownIn: [PyStr]) -> Bool {
    i1 > 0 && rawBare[i1..<i2].allSatisfy { slangUnits.contains($0) && isUnitShown($0, shownIn) }
      && (number(rawTokens[i1 - 1]) || numberWords.contains(rawBare[i1 - 1]))
  }

  /// A changed stretch the cleanup may write as it did: spoken symbols joined, or what follows a
  /// correction cue, written as said, joined or licensed.
  func disfluentReplacement(_ i1: Int, _ i2: Int, _ j1: Int, _ j2: Int) -> Bool {
    let written = cleanTokens[j1..<j2]
    if spokenSymbolsJoined(Array(rawTokens[i1..<i2]), Array(written)) { return true }
    if slangUnit(i1, i2, Array(written)) && written.allSatisfy({ writtenUnits.contains(bare($0)) }) { return true }
    guard let found = findCue(Array(rawBare[i1..<i2]), Array(marks[i1..<i2])), i1 + found.end < i2,
      found.end <= retractedWords
    else { return false }
    let end = found.end
    guard corrects(Array(rawBare[i1..<i1 + found.start]), Array(rawBare[(i1 + end)..<i2]), found.cue) else { return false }
    let rest = i1 + end
    return written.map { bare($0) } == Array(rawBare[rest..<i2])
      || spokenSymbolsJoined(Array(rawTokens[rest..<i2]), Array(written))
      || licensed(written, rest, i2)
  }

  let matcher = SequenceMatcher(a: rawBare, b: cleanTokens.map { bare($0) }, autojunk: false)
  for op in matcher.opcodes() {
    var (i1, i2, j1, j2) = (op.i1, op.i2, op.j1, op.j2)
    switch op.tag {
    case .equal:
      out.append(contentsOf: cleanTokens[j1..<j2])

    case .insert:  // nothing was said there, so nothing is written
      let added = cleanTokens[j1..<j2].filter { !bare($0).isEmpty }
      counts.removed += added.count
      if added.isEmpty {
        out.append(contentsOf: cleanTokens[j1..<j2])
      } else if j2 == cleanTokens.count, let last = out.last, Py.trailingRun(last, of: endMarks) == nil,
        let mark = Py.trailingRun(cleanTokens[j2 - 1], of: endMarks)
      {
        out[out.count - 1] += mark.run  // the text still ends where the cleanup ended it
      }

    case .replace where disfluencies && disfluentReplacement(i1, i2, j1, j2):
      out.append(contentsOf: cleanTokens[j1..<j2])

    case .replace:
      // peel word-for-word edits off both ends ("says twenty five" -> "said 25": "says" comes back, "25"
      // stays), then keep or revert what is left
      var head: [PyStr] = [], tail: [PyStr] = []
      var pending: PyStr = []  // punctuation of a peeled word, for the end of what comes back
      let stretch = rawBare[i1..<i2]
      while i1 < i2 && j1 < j2 && !number(rawTokens[i1]) && !(license(cleanTokens[j1]) || unitFor(cleanTokens[j1], stretch)) {
        let mark = trailing(cleanTokens[j1])
        head.append(cased(rawTokens[i1], like: cleanTokens[j1]))
        pending = mark != nil && trailing(rawTokens[i1]) == nil ? mark! : []
        (i1, j1) = (i1 + 1, j1 + 1)
      }
      while i1 < i2 && j1 < j2 && !number(rawTokens[i2 - 1])
        && !(license(cleanTokens[j2 - 1]) || unitFor(cleanTokens[j2 - 1], stretch))
      {
        let mark = trailing(cleanTokens[j2 - 1])
        let word = rawTokens[i2 - 1]
        tail.insert(word + (mark != nil && trailing(word) == nil ? mark! : []), at: 0)
        (i2, j2) = (i2 - 1, j2 - 1)
      }
      if !pending.isEmpty && j1 == j2 && i1 < i2 && tail.isEmpty {
        // "it's." -> "it is.": the full stop goes after the last word put back
        if trailing(rawTokens[i2 - 1]) != nil { pending = [] }
      } else if !pending.isEmpty {  // "She said." -> "She says."; "left. Claude" -> "leaves. Claude"
        head[head.count - 1] += pending
        pending = []
      }
      out.append(contentsOf: head)
      if i1 < i2 || j1 < j2 {
        if j1 < j2 && licensed(cleanTokens[j1..<j2], i1, i2) {
          out.append(contentsOf: cleanTokens[j1..<j2])
        } else if i1 < i2 {
          let mark = j1 < j2 && tail.isEmpty ? trailing(cleanTokens[j2 - 1]) : nil
          var words = Array(rawTokens[i1..<i2])
          if j1 < j2 && head.isEmpty { words[0] = cased(words[0], like: cleanTokens[j1]) }
          putBack(words, mark ?? pending)
          counts.reverted += i2 - i1
        }
      }
      out.append(contentsOf: tail)
      counts.reverted += head.count + tail.count

    case .delete where disfluencies && (disfluentStretch(rawBare, i1, i2, marks, ends) || slangUnit(i1, i2, Array(cleanTokens[max(0, j1 - 1)..<j1])) || symbolWritten(i1, i2, j1)):
      break

    case .delete:
      var kept: [PyStr] = []
      for i in i1..<i2 {
        let word = rawBare[i]
        // a repeat of a word kept just outside this stretch, or of one already handled inside it: of
        // "can can" dropped whole, one "can" comes back
        let isRepeat =
          (i > i1 && rawBare[i - 1] == word)
          || (i == i1 && i > 0 && rawBare[i - 1] == word)
          || (i == i2 - 1 && i + 1 < rawBare.count && rawBare[i + 1] == word)
        if !word.isEmpty && !casualDroppable.contains(word) && !isRepeat { kept.append(rawTokens[i]) }
      }
      if !kept.isEmpty {
        // "Send it to me." + "please" reads "Send it to me please.": the punctuation that ended the
        // cleaned text moves past the words put back at its end (a comma before "and" stays put)
        var trailingMark: PyStr = []
        if j1 == cleanTokens.count, let last = out.last, let mark = Py.trailingRun(last, of: endMarks) {
          out[out.count - 1] = Array(last[..<mark.start])
          trailingMark = mark.run
        }
        putBack(kept, trailingMark)
        counts.restored += kept.count
      }
    }
  }
  return (out.map { String(py: $0) }.joined(separator: " "), counts)
}
