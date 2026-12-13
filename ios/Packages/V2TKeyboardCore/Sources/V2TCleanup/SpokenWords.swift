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
/// A restart that is not said again whole must break off, with no pause, on a word that cannot end a clause, or
/// be a question opener and its subject ("can you | could you"), so "I did it, | I regret it" is a clause, not a
/// false start. Prepositions that often end one ("I came in | I went out") are not listed.
let brokenOff = words("to the a an of and but or if my your our their gonna wanna")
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
/// Symbols that glue the words either side into one name, so a joined word never ends on one or starts on one
/// right after another join; a dash may start a flag ("-e -o") and a slash may end a path ("/tmp/").
let glueSymbols = words("at dot underscore")
/// ... and those that never start a joined word right after another one ("foo/bar /baz"); a dash may ("-e -o").
let joiningSymbols = glueSymbols.union(words("slash backslash colon"))
private let symbolChars = Set(symbolFor.values)
/// An amount said with a slang unit, and how it may be written when the unit goes: one of `prefixes`, the
/// amount, one of `suffixes` ("forty bucks" -> "$40", "two grand" -> "2,000" or "2K", "256 megs" -> "256 MB"); the
/// suffix "000" stands for the amount times a thousand in digits ("1.5 grand" -> "1,500", never "1.5000").
let unitForms: [PyStr: (prefixes: [PyStr], suffixes: [PyStr])] = {
  func form(_ prefixes: [String], _ suffixes: [String]) -> (prefixes: [PyStr], suffixes: [PyStr]) {
    (prefixes.map(\.py), suffixes.map(\.py))
  }
  let dollars = form(["$"], [""]), thousands = form(["", "$", "£"], ["000", "k", " k"])
  let megs = form([""], ["mb", " mb"]), gigs = form([""], ["gb", " gb"])
  return [
    "bucks".py: dollars, "buck".py: dollars, "quid".py: form(["£"], [""]), "grand".py: thousands,
    "k".py: thousands, "megs".py: megs, "meg".py: megs, "gigs".py: gigs, "gig".py: gigs,
  ]
}()
let slangUnits = Set(unitForms.keys)
let writtenUnits = words("k m bn mb gb kb tb")
/// The written unit word a slang unit may become on its own ("two gigs" -> "2 GB").
let unitWritten: [PyStr: PyStr] = [
  "grand".py: "k".py, "k".py: "k".py, "megs".py: "mb".py, "meg".py: "mb".py, "gigs".py: "gb".py, "gig".py: "gb".py,
]
/// "like" is a filler only where something shows it: a pause beside it, or one of these after it.
let likeFillerBefore = words("really so totally literally just very super way basically actually honestly pretty kinda")
/// "like" before an amount is a filler (backends.LIKE_AMOUNT_WORDS, LIKE_APPROXIMATORS).
let likeApproximators = words("almost about around roughly nearly approximately")
/// ... and only an amount of something measured (backends.LIKE_MEASURES).
let likeMeasures = words(
  "seconds second secs sec minutes minute mins min hours hour hrs hr days day weeks week months month years year "
    + "decades miles mile km kilometres kilometers kilometre kilometer metres meters metre meter feet foot inches "
    + "inch pounds lbs kg kilos kilograms grams percent dollars dollar bucks quid euros grand k times")
private let likeRun = words("and a an half point")
/// "like" before an amount goes only in one closed template (backends.LIKE_AMOUNT_AFTER, LIKE_ING_VERBS,
/// LIKE_ING_AFTER, LIKE_RATE), ending at a pause.
let likeAmountAfter = words(
  "been have has had i've we've you've they've took take takes cost costs paid pay pays spent spend spends got "
    + "get gets wait waits weighs weigh at for")
let likeBeenAfter = words("it's its it'd it'll")
let likeIngVerbs = words(
  "running driving walking biking cycling riding hiking swimming commuting flying travelling traveling doing "
    + "making earning paying spending saving waiting losing gaining lifting averaging charging")
let likeIngAfter = words("am is are was were be been i'm he's she's it's we're you're they're")
/// "what" and "how", also contracted with a curly apostrophe, which bare drops (backends._QUESTION_WORDS).
let questionWords = words("what whats whatve how hows howve")
let likeRate = words("a an per each")

/// Whether a token, without its trailing marks, is a number in digits as "like" may come before it
/// (backends._LIKE_NUMBER: an optional sign, a digit, digits with ",", "." or ":", an optional "%", "k" or "m").
func likeNumber(_ token: PyStr) -> Bool {
  var t = stripTrailing(token)[...]
  if let first = t.first, "-$\u{00a3}\u{20ac}~".unicodeScalars.contains(first) { t = t.dropFirst() }
  guard let lead = t.first, lead.value >= 48 && lead.value <= 57 else { return false }
  if let last = t.last, "%kKmM".unicodeScalars.contains(last) { t = t.dropLast() }
  return t.allSatisfy { ($0.value >= 48 && $0.value <= 57) || $0 == "," || $0 == "." || $0 == ":" }
}
/// The most raw words one written form may stand for, and how many kept words either side of a change a
/// form may take in ("40 [bucks]" -> "$40").
let pieceWords = 12
/// ... and the most raw words one joined word may stand for ("first dot middle dot last at team dot example dot co dot uk").
let joinWords = 24
let templateReach = 3
/// The most written words one form may be ("clock code" -> "Claude Code"), and the longest changed stretch
/// writtenAs cuts into pieces; a longer one is a rewrite.
let pieceWritten = 3
let templateWords = 40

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
func withoutFillers(_ words: ArraySlice<PyStr>) -> [PyStr] {
  var out: [PyStr] = [], i = words.startIndex
  while i < words.endIndex {
    if let p = fillerPhrases.first(where: { i + $0.count <= words.endIndex && Array(words[i..<i + $0.count]) == $0 }) {
      i += p.count
    } else {
      out.append(words[i])
      i += 1
    }
  }
  return out
}

func withoutFillers(_ words: [PyStr]) -> [PyStr] { withoutFillers(words[...]) }

func isAmount(_ word: PyStr) -> Bool { word.contains(where: Py.isDigit) || cardinals.contains(word) }

/// Whether `correction`, said after `cue`, corrects `retracted`, said before it (backends.corrects).
func corrects(_ retracted: [PyStr], _ correction: [PyStr], _ cue: [PyStr]) -> Bool {
  if strongCues.contains(cue) { return true }
  let said = withoutFillers(retracted), then = withoutFillers(correction)
  guard let first = said.first, let next = then.first, said.count <= retractedWeak else { return false }
  if said.allSatisfy(isAmount) { return isAmount(next) }
  return first == next && !pronouns.contains(first) && then.count >= said.count
    && zip(said.dropFirst(), then.dropFirst()).allSatisfy { isAmount($0) == isAmount($1) }
}

private func isASCIIDigit(_ c: Unicode.Scalar) -> Bool { c.value >= 48 && c.value <= 57 }

private func dropLeadingZeros(_ text: PyStr) -> PyStr { Array(text.drop { $0 == "0" }) }

/// `digits` (a number written with at most one point) times a thousand, in digits with no leading zeros, or nil
/// when that is not a whole number (backends._thousands).
func thousands(_ digits: PyStr) -> PyStr? {
  let point = digits.firstIndex(of: ".")
  let whole = point.map { Array(digits[..<$0]) } ?? digits
  let frac = point.map { Array(digits[($0 + 1)...]) } ?? []
  if frac.count > 3 || frac.contains(".") { return nil }
  let scaled = dropLeadingZeros(whole + frac + Array(repeating: "0", count: 3 - frac.count))
  return scaled.isEmpty ? ["0"] : scaled
}

private let onesValue: [PyStr: Int] = {
  var table: [PyStr: Int] = ["oh".py: 0]
  for (n, w) in ("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen "
    + "sixteen seventeen eighteen nineteen").split(separator: " ").enumerated()
  {
    table[String(w).py] = n
  }
  return table
}()
private let tensValue: [PyStr: Int] = Dictionary(
  uniqueKeysWithValues: "twenty thirty forty fifty sixty seventy eighty ninety".split(separator: " ").enumerated()
    .map { (String($1).py, 10 * ($0 + 2)) })
private let scalesValue: [PyStr: Int] = [
  "thousand".py: 1000, "million".py: 1_000_000, "billion".py: 1_000_000_000, "trillion".py: 1_000_000_000_000,
]

/// An amount said in words, in digits ("twenty five" -> "25", "one and a half" -> "1.5", "nineteen hundred" ->
/// "1900", "half a million" -> "500000"), or nil when the words are not one number as English says it
/// (backends._spoken_amount). Its grammar bounds the value well inside Int.
func spokenAmount(_ words: [PyStr]) -> PyStr? {
  enum Kind { case ones, teen, tens }
  var total = 0, group = 0, frac = 0  // frac in thousandths; group is the part below the next scale
  var kind: Kind? = nil
  var hundred = false, zero = false, said = false
  var lastScale: Int? = nil
  let half = "half".py, quarter = "quarter".py
  for (i, w) in words.enumerated() {
    let near = (i > 0 ? [words[i - 1]] : []) + (i + 1 < words.count ? [words[i + 1]] : [])
    if w == "a".py && (near.contains(half) || near.contains(quarter)) { continue }  // "half a", "a quarter"
    let n: Int? = w == "a".py ? 1 : (onesValue[w] ?? tensValue[w])
    if w == "zero".py || w == "oh".py {
      if said { return nil }
      zero = true
    } else if let n {
      if zero || kind == .ones || kind == .teen || (kind == .tens && n >= 10) { return nil }
      group += n
      kind = n >= 20 ? .tens : n >= 10 ? .teen : .ones
    } else if w == "hundred".py {
      if zero || hundred || frac > 0 || !(1...99).contains(group) { return nil }
      (group, hundred, kind) = (group * 100, true, nil)
    } else if let scale = scalesValue[w] {  // the fraction scales too ("two and a half million")
      if zero || (group == 0 && frac == 0) || (lastScale.map { scale >= $0 } ?? false) { return nil }
      total += group * scale + frac * scale / 1000  // (group * 1000 + frac) * scale / 1000, with no overflow
      (group, frac, hundred, kind, lastScale) = (0, 0, false, nil, scale)
    } else if w == half || w == quarter {  // after a number only as "<n> and a half", with no scale before
      if frac > 0 || zero
        || ((total > 0 || group > 0) && (total > 0 || Array(words[max(0, i - 2)..<i]) != ["and".py, "a".py]))
      {
        return nil
      }
      frac = w == half ? 500 : 250
    } else if w == "point".py {
      let places = Array(words[(i + 1)...])
      guard frac == 0, (1...3).contains(places.count), places.allSatisfy({ (onesValue[$0] ?? 10) <= 9 }) else { return nil }
      let digits = places.map { String(onesValue[$0]!) }.joined()
      frac = Int(digits + String(repeating: "0", count: 3 - places.count))!
      said = true
      break
    } else if w != "and".py || !said || i == words.count - 1 {  // "and" only inside an amount
      return nil
    }
    said = true
  }
  guard said else { return nil }
  let whole = total + group
  guard frac > 0 else { return String(whole).py }
  var fraction = Array(String(repeating: "0", count: 3 - String(frac).count) + String(frac))
  while fraction.last == "0" { fraction.removeLast() }
  return (String(whole) + "." + String(fraction)).py
}

/// A number in digits as compared: no leading zeros before the point, none trailing after it
/// (backends._canonical).
func canonicalNumber(_ number: PyStr) -> PyStr {
  let point = number.firstIndex(of: ".")
  let whole = point.map { Array(number[..<$0]) } ?? number
  var frac = point.map { Array(number[($0 + 1)...]) } ?? []
  while frac.last == "0" { frac.removeLast() }
  let head = dropLeadingZeros(whole)
  return (head.isEmpty ? (frac.isEmpty ? ["0"] : []) : head) + (frac.isEmpty ? [] : ["."] + frac)
}

let ordinals: [PyStr: PyStr] = Dictionary(uniqueKeysWithValues: zip(
  "first second third fourth fifth sixth seventh eighth ninth tenth".split(separator: " ").map { String($0).py },
  "one two three four five six seven eight nine ten".split(separator: " ").map { String($0).py }))
private let ordinalSuffixes: [PyStr] = ["st".py, "nd".py, "rd".py, "th".py]
private let secondSuffixes: [PyStr] = ["s", "sec", "secs", "second", "seconds", "-second", "-seconds"].map(\.py)
/// The number words that say an amount, or join one: a number written in digits for them must say the same
/// amount (#258; backends.AMOUNT_WORDS).
let amountWords: Set<PyStr> = Set(onesValue.keys).union(tensValue.keys).union(scalesValue.keys).union(ordinals.keys)
  .union(words("hundred half quarter point and a"))
/// The major units of money, which may join a whole amount and its cents (backends.MONEY_WORDS).
let moneyWords = words("dollar dollars pound pounds euro euros")
private let scaleSuffixes: [(suffix: PyStr, power: Int)] = [("k".py, 3), ("m".py, 6), ("b".py, 9), ("bn".py, 9)]

/// A number written in digits (backends.WrittenNumber): its digits with any ".", "," or ":", whether it is
/// negative, the power of ten a scale letter after it stands for, whether a currency symbol comes before it and
/// whether a cent sign follows it, whether an ordinal suffix does and whether a unit of seconds does.
struct WrittenNumber: Equatable {
  var text: PyStr
  var negative: Bool
  var scale: Int
  var money: Bool
  var cent: Bool
  var ordinal: Bool
  var seconds: Bool
}

/// `number` (digits with at most one point) times ten to `places` (backends._shift).
func shifted(_ number: PyStr, _ places: Int) -> PyStr {
  let point = number.firstIndex(of: ".")
  let whole = point.map { Array(number[..<$0]) } ?? number
  let frac = point.map { Array(number[($0 + 1)...]) } ?? []
  let digits = whole + frac, at = whole.count + places
  if at <= 0 { return "0.".py + PyStr(repeating: "0", count: -at) + digits }
  if at >= digits.count { return digits + PyStr(repeating: "0", count: at - digits.count) }
  return Array(digits[..<at]) + ["."] + Array(digits[at...])
}

private func isASCIILetter(_ c: Unicode.Scalar) -> Bool { (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") }

private let clockSuffixes: [PyStr] = ["a.m.", "p.m.", "am", "pm"].map(\.py)
/// All letter suffixes a plain number token (not a dictionary term) may carry, longest first
/// (backends._NUMBER_SUFFIXES).
private let numberSuffixes: [PyStr] = (
  scaleSuffixes.map(\.suffix) + ordinalSuffixes + secondSuffixes + clockSuffixes
).sorted { $0.count > $1.count }

/// Removes the first 1..3 ASCII letters immediately before `$`, `£` or `€` (backends._CURRENCY_PREFIX).
private func stripCurrencyPrefix(_ s: PyStr) -> PyStr {
  for i in s.indices where s[i] == "$" || s[i] == "\u{00a3}" || s[i] == "\u{20ac}" {
    var lo = i
    while lo > 0 && i - lo < 3 && isASCIILetter(s[lo - 1]) { lo -= 1 }
    if lo < i { return Array(s[..<lo] + s[i...]) }
  }
  return s
}

/// The numbers written in digits in `token`, in order, each with the signs between the number before and it and
/// those after it up to the next, or nil when it holds another kind of digit or — unless `allowWords` is set for
/// a dictionary term — letters outside recognized currency prefixes and number suffixes (backends._written_numbers).
func writtenNumbers(_ token: PyStr, allowWords: Bool = false) -> [WrittenNumber]? {
  var spans: [(start: Int, end: Int)] = []
  var i = 0
  let n = token.count
  while i < n {
    let c = token[i]
    let leadingPoint = c == "." && i + 1 < n && isASCIIDigit(token[i + 1]) && !(i > 0 && isASCIIDigit(token[i - 1]))
    if isASCIIDigit(c) || leadingPoint {
      let start = i
      while i < n && (isASCIIDigit(token[i]) || (",.:".unicodeScalars.contains(token[i]) && i + 1 < n && isASCIIDigit(token[i + 1]))) {
        i += 1
      }
      spans.append((start, i))
    } else if Py.isDigit(c) {
      return nil
    } else {
      i += 1
    }
  }
  var out: [WrittenNumber] = []
  for (k, span) in spans.enumerated() {
    let prefix = Array(token[(k > 0 ? spans[k - 1].end : 0)..<span.start])
    let after = Array(token[span.end..<(k + 1 < spans.count ? spans[k + 1].start : n)])
    func suffix(_ words: [PyStr]) -> Bool {
      words.contains { w in
        w.count <= after.count && Py.lower(Array(after[..<w.count])) == w && !(w.count < after.count && isASCIILetter(after[w.count]))
      }
    }
    if !allowWords {
      if k == 0 && stripCurrencyPrefix(prefix).contains(where: Py.isAlpha) { return nil }
      var rest = after
      for w in numberSuffixes {
        if w.count <= rest.count && Py.lower(Array(rest[..<w.count])) == w && !(w.count < rest.count && isASCIILetter(rest[w.count])) {
          rest = Array(rest[w.count...])
          break
        }
      }
      if k + 1 < spans.count { rest = stripCurrencyPrefix(rest) }
      if rest.contains(where: Py.isAlpha) { return nil }
    }
    let scale = scaleSuffixes.first { suffix([$0.suffix]) }?.power ?? 0
    out.append(WrittenNumber(
      text: Array(token[span.start..<span.end]),
      negative: k == 0
        && prefix.indices.contains { j in (prefix[j] == "-" || prefix[j] == "\u{2212}") && !(j > 0 && isASCIILetter(prefix[j - 1])) },
      scale: scale,
      money: prefix.contains { $0 == "$" || $0 == "\u{00a3}" || $0 == "\u{20ac}" }, cent: after.contains("\u{00a2}"),
      ordinal: suffix(ordinalSuffixes), seconds: suffix(secondSuffixes)))
  }
  return out
}

/// Whether `text` is digits grouped in thousands by commas, with any decimals ("2,500", "1,000.5").
private func groupedInThousands(_ text: PyStr) -> Bool {
  let point = text.firstIndex(of: ".")
  let whole = point.map { Array(text[..<$0]) } ?? text
  if let point {
    let frac = text[(point + 1)...]
    guard !frac.isEmpty, frac.allSatisfy(isASCIIDigit) else { return false }
  }
  let groups = whole.split(separator: ",", omittingEmptySubsequences: false)
  guard groups.count >= 2, (1...3).contains(groups[0].count) else { return false }
  return groups.allSatisfy { $0.allSatisfy(isASCIIDigit) } && groups.dropFirst().allSatisfy { $0.count == 3 }
}

/// "cents" or "pence" after an amount: none, left out by the cleanup, or kept (backends._says_number's `cents`).
enum CentsWord { case none, dropped, kept }

/// How a "second" an amount ended on is read: not there, as "two" before an ordinal suffix, or as the unit of time
/// (backends._says_number's `second`).
enum SecondWord { case none, ordinal, unit }

/// Digits grouped in thousands by commas without them; any other text as it is (backends._ungrouped).
func ungrouped(_ text: PyStr) -> PyStr { groupedInThousands(text) ? text.filter { $0 != "," } : text }

/// The value checks of backends.numbers_said and its helpers, with spokenAmount remembered for one guard call.
final class AmountReader {
  private var amounts: [[PyStr]: PyStr?] = [:]

  /// spokenAmount, remembered, with an ordinal read as its amount only at the end (backends._amount_of).
  func amount(_ words: ArraySlice<PyStr>) -> PyStr? {
    let key = Array(words)
    if let known = amounts[key] { return known }
    var value: PyStr? = nil
    if !key.dropLast().contains(where: { ordinals[$0] != nil }) {
      value = spokenAmount(key.isEmpty ? key : Array(key.dropLast()) + [ordinals[key[key.count - 1]] ?? key[key.count - 1]])
    }
    amounts[key] = .some(value)
    return value
  }

  /// Whether an amount said in `words` runs across `at` (backends._crosses).
  func crosses(_ words: ArraySlice<PyStr>, _ at: Int) -> Bool {
    let base = words.startIndex
    for a in 0..<at {
      for b in (at + 1)...max(at + 1, words.count) where b <= words.count {
        if amount(words[(base + a)..<(base + b)]) != nil { return true }
      }
    }
    return false
  }

  /// A whole amount said in `words`, in digits, or "0" for "zero" or "oh"; never "a" alone (backends._whole_digits).
  func wholeDigits(_ words: ArraySlice<PyStr>) -> PyStr? {
    if words.count == 1 && (words.first == "zero".py || words.first == "oh".py) { return "0".py }
    if words.count == 1 && words.first == "a".py { return nil }
    // a number the dictation has in digits
    if words.count == 1, let w = words.first, !w.isEmpty, w.allSatisfy(isASCIIDigit) { return w }
    guard let value = amount(words), !value.contains(".") else { return nil }
    return value
  }

  /// Whether number words read as `digits`, one whole amount or several back to back (backends._reads_as).
  func readsAs(_ words: ArraySlice<PyStr>, _ digits: ArraySlice<Unicode.Scalar>, alone: Bool = true) -> Bool {
    if words.isEmpty { return digits.isEmpty }
    let base = words.startIndex
    for end in 1...words.count {
      // an ordinal counts only in one whole amount alone
      if words[base..<(base + end)].contains(where: { ordinals[$0] != nil }) && !(alone && end == words.count) { continue }
      guard let part = wholeDigits(words[base..<(base + end)]), digits.starts(with: part) else { continue }
      if end < words.count && crosses(words, end) { continue }
      if readsAs(words[(base + end)...], digits.dropFirst(part.count), alone: false) { return true }
    }
    return false
  }

  /// Whether number words, cut where no amount runs across, read as `parts` in order (backends._reads_in_parts).
  func readsInParts(_ words: ArraySlice<PyStr>, _ parts: ArraySlice<PyStr>) -> Bool {
    guard let first = parts.first else { return false }
    if parts.count == 1 { return readsAs(words, first[...], alone: false) }
    let base = words.startIndex
    for end in 1..<max(1, words.count) {
      if !crosses(words, end) && readsAs(words[base..<(base + end)], first[...], alone: false)
        && readsInParts(words[(base + end)...], parts.dropFirst())
      {
        return true
      }
    }
    return false
  }

  /// The amount said in `words`, or a decimal before a scale (backends._piece_amount).
  func pieceAmount(_ words: ArraySlice<PyStr>) -> PyStr? {
    if words.count == 1 && words.first == "a".py { return nil }
    if words.count == 1, let w = words.first, isPlainNumber(w) { return w }  // a number the dictation has in digits
    if let value = amount(words) { return value }
    guard words.count > 1, let last = words.last, let scale = scalesValue[last],
      let inner = amount(words.dropLast())
    else { return nil }
    return shifted(inner, String(scale).count - 1)
  }

  /// Whether number words say the number `written` (backends._says_number).
  func saysNumber(
    _ words: ArraySlice<PyStr>, _ written: WrittenNumber, minus: Bool, cents: CentsWord, clock: Bool,
    second: SecondWord = .none
  ) -> Bool {
    if written.negative != minus || (written.cent && (written.money || cents != .dropped)) { return false }
    if (second == .ordinal && !written.ordinal) || (second == .unit && !written.seconds) { return false }
    let text = ungrouped(written.text)
    let separators: Set<Unicode.Scalar> = [".", ",", ":"]
    let plain = !text.contains(",") && !text.contains(":") && text.filter({ $0 == "." }).count <= 1
    let value = pieceAmount(words)
    if cents != .none && written.money {
      guard cents == .dropped, written.scale == 0, plain, let value else { return false }
      return canonicalNumber(shifted(value, -2)) == canonicalNumber(text)
    }
    if written.scale > 0 {
      guard plain, let value else { return false }
      return canonicalNumber(value) == canonicalNumber(shifted(text, written.scale))
    }
    if !text.contains(where: separators.contains) {
      return readsAs(words, text[...]) || (value.map { canonicalNumber($0) == canonicalNumber(text) } ?? false)
    }
    if plain, let value, canonicalNumber(value) == canonicalNumber(text) { return true }
    let parts = text.split(omittingEmptySubsequences: false, whereSeparator: separators.contains).map(Array.init)
    let seps = text.filter(separators.contains)
    if clock && seps == [":"] && parts[1] == "00".py && readsAs(words, parts[0][...], alone: false) { return true }
    if words.contains("point".py) {
      let segments = words.split(separator: "point".py, omittingEmptySubsequences: false)
      // "point" is written as a point: "one point five" is never "1:5"
      return seps.allSatisfy { $0 == "." } && segments.count == parts.count
        && zip(segments, parts).allSatisfy { readsAs($0, $1[...], alone: false) }
    }
    return !parts.contains([]) && readsInParts(words, parts[...])
  }

  /// Whether the numbers `written` in digits, in order, are the amounts said in `runs`, in order; `compounds`
  /// maps a run to the amount it says with the next one when a unit of money joins them (backends.numbers_said).
  func numbersSaid(
    _ runs: [(variants: [(words: [PyStr], second: SecondWord)], minus: Bool, cents: CentsWord, clock: Bool)],
    _ written: [WrittenNumber],
    _ compounds: [Int: PyStr] = [:]
  ) -> Bool {
    var reach: [Set<Int>] = [[0]] + runs.map { _ in [] }
    for (r, run) in runs.enumerated() {
      for (words, second) in run.variants {
        let all = words[...]
        for start in reach[r] {
          var seen: Set<[Int]> = [], todo: [[Int]] = [[0, start]]
          while let state = todo.popLast() {
            let (s, k) = (state[0], state[1])
            if !seen.insert(state).inserted { continue }
            if s == words.count {
              reach[r + 1].insert(k)
              continue
            }
            if words[s] == "and".py || (s == 0 && !run.minus && (words[s] == "a".py || words[s] == "oh".py)) {
              todo.append([s + 1, k])
            }
            if s > 0 && crosses(all, s) { continue }
            if k < written.count {
              for e in (s + 1)...words.count {
                if e < words.count && crosses(all, e) { continue }
                if saysNumber(all[s..<e], written[k], minus: run.minus && s == 0,
                  cents: e == words.count ? run.cents : .none, clock: run.clock && e == words.count,
                  second: e == words.count ? second : .none)
                {
                  todo.append([e, k + 1])
                }
              }
            }
          }
        }
      }
      if let compound = compounds[r] {
        for start in reach[r] where start < written.count {
          let number = written[start]
          if number.money && !number.cent && !number.negative && number.scale == 0 && canonicalNumber(ungrouped(number.text)) == compound {
            reach[r + 2].insert(start + 1)
          }
        }
      }
    }
    return reach[runs.count].contains(written.count)
  }
}

/// Whether `text` is a prefix of `forms`, the amount `digits` and a suffix; the suffix "000" asks for the
/// amount times a thousand in digits (backends._shows_amount).
func showsAmount(_ text: PyStr, _ forms: (prefixes: [PyStr], suffixes: [PyStr]), _ digits: PyStr) -> Bool {
  for p in forms.prefixes {
    for s in forms.suffixes {
      if s == "000".py {
        guard text.starts(with: p) else { continue }
        let rest = Array(text[p.count...])
        guard !rest.isEmpty, rest.allSatisfy(isASCIIDigit) else { continue }
        if dropLeadingZeros(rest) == thousands(digits) { return true }
        continue
      }
      guard text.count > p.count + s.count, text.starts(with: p), Array(text.suffix(s.count)) == s else { continue }
      let middle = Array(text[p.count..<text.count - s.count])
      let numeral = middle.filter { $0 != "." }
      if middle.count - numeral.count <= 1 && !numeral.isEmpty && numeral.allSatisfy(isASCIIDigit)
        && canonicalNumber(middle) == canonicalNumber(digits)
      {
        return true
      }
    }
  }
  return false
}

/// What casual cleanup may do to a raw transcript with `disfluencies` (#253), worked out from the raw alone,
/// whatever the model wrote (#255; backends.DisfluencyPlan): `drops` holds the stretches it may leave out
/// whole, and `unit` and `joined` the written forms a stretch may take.
struct DisfluencyPlan {
  let tokens: [PyStr], bareTokens: [PyStr], marks: [Bool], ends: [Bool]
  private(set) var drops: Set<[Int]> = []
  private(set) var dropsFrom: [Int: [Int]] = [:]
  /// The word whose repeat lets a restart go; keepSpokenWords never lets a restart and its witness both go.
  private(set) var witness: [[Int]: Int] = [:]
  /// Where the whole amount said before each slang unit starts, fillers aside, so its written form is never split.
  private(set) var amountStart: [Int: Int] = [:]
  private var fillerWords: Set<Int> = []
  private var restartFillers: Set<Int> = []
  private var inside: Set<Int> = []  // inside one of those, where a restart never starts or ends
  /// The "at" an address's later dot or underscore belongs to: when that "at" is written "@", the dot is written
  /// in the same joined word (backends.DisfluencyPlan.address_head).
  private(set) var addressHead: [Int: Int] = [:]
  private var after: [Int: [PyStr]] = [:]

  init(_ tokens: [PyStr]) {
    self.tokens = tokens
    bareTokens = tokens.map { bare($0) }
    marks = tokens.map { Py.trailingRun($0, of: trailingMarks) != nil }
    ends = tokens.map { Py.trailingRun($0, of: endMarks) != nil }
    let fillerSpans = fillers()
    // the words that are fillers where they stand ("kind of" in "one kind of gig" is not)
    fillerWords = Set(fillerSpans.flatMap { $0[0]..<$0[1] })
    // ... and those a restart is compared without: a filler phrase where it is one, a pause aside
    for at in bareTokens.indices {
      if let p = fillerAt(at), isFiller(p, at, pause: false) {
        restartFillers.formUnion(at..<at + p.count)
        inside.formUnion((at + 1)..<(at + p.count))
      }
    }
    // back along words joined by spoken symbols, with no pause or plain space between (backends.address_head)
    for (g, w) in bareTokens.enumerated() where w == "dot".py || w == "underscore".py {
      var k = g - 1  // a word, then a symbol before it, and so on back to the "at"
      while k >= 1 && !bareTokens[k].isEmpty && symbolFor[bareTokens[k]] == nil && !marks[k]
        && glueSymbols.contains(bareTokens[k - 1]) && !marks[k - 1]
      {
        if bareTokens[k - 1] == "at".py {
          addressHead[g] = k - 1
          break
        }
        k -= 2
      }
    }
    let licensedAlone = sameWords(fillerSpans.union(retractions()))
    let restartSpans = sameWords(restarts())
    drops = licensedAlone.union(restartSpans)
    for span in restartSpans.subtracting(licensedAlone) {
      if let w = witnessOf(span[0], span[1]) { witness[span] = w }
    }
    for (u, w) in bareTokens.enumerated() where unitForms[w] != nil {
      if u > 0, let s = (max(0, u - pieceWords)..<u).first(where: { amount($0, u) != nil }) { amountStart[u] = s }
    }
    for span in drops.sorted(by: { ($0[0], $0[1]) < ($1[0], $1[1]) }) { dropsFrom[span[0], default: []].append(span[1]) }
  }

  private func fillerAt(_ at: Int) -> [PyStr]? {
    fillerPhrases.first { at + $0.count <= bareTokens.count && Array(bareTokens[at..<at + $0.count]) == $0 }
  }

  /// Whether the filler phrase `p` at `at` is a filler there (backends.DisfluencyPlan._is_filler).
  private func isFiller(_ p: [PyStr], _ at: Int, pause: Bool = true) -> Bool {
    let end = at + p.count - 1
    let before = at > 0 && marks[at - 1]
    if at > 0, let kept = fillerKeptAfter[p], kept.contains(bareTokens[at - 1]) { return false }
    if pause && pausedFillers.contains(p) && !(before || marks[end]) { return false }
    if openingVerbs.contains(p) && (at == 0 || ends[at - 1]) && !marks[end] { return false }
    if p == ["like".py]
      && !(before || marks[end] || (end + 1 < bareTokens.count && likeFillerBefore.contains(bareTokens[end + 1]))
        || (end + 1 < bareTokens.count && fillerAt(end + 1) != nil) || amountLike(at))
    {
      return false
    }
    return true
  }

  /// Whether "like" at `at` sits in the closed template where it only means "about" (backends.DisfluencyPlan._amount_like).
  private func amountLike(_ at: Int) -> Bool {
    let start = ((0..<at).last { ends[$0] }).map { $0 + 1 } ?? 0
    if at == start || marks[at - 1] || (start..<at).contains(where: { w in
      questionWords.contains(Array(bareTokens[w].prefix { $0 != "'" }))
    }) {
      return false
    }
    let word = bareTokens[at - 1]
    if likeIngVerbs.contains(word) {
      if !(at - 1 == start || likeIngAfter.contains(bareTokens[at - 2])) { return false }
    } else if !likeAmountAfter.contains(word) {
      return false
    } else if word == "been".py
      && !(at - 2 >= start
        && (likeBeenAfter.contains(bareTokens[at - 2])
          || (at - 3 >= start && bareTokens[at - 3] == "it".py
            && ["has", "had", "will", "would"].map(\.py).contains(bareTokens[at - 2]))))
    {
      return false
    }
    guard let unit = measuredAmount(at + 1) else { return false }
    return unitEnds(unit)
  }

  /// Whether the amount ends at the unit, at a pause or after a rate (backends.DisfluencyPlan._unit_ends).
  private func unitEnds(_ unit: Int) -> Bool {
    if marks[unit] || unit + 1 == bareTokens.count { return true }
    return likeRate.contains(bareTokens[unit + 1]) && unit + 2 < bareTokens.count && !marks[unit + 1]
      && likeMeasures.contains(bareTokens[unit + 2]) && unitEnds(unit + 2)
  }

  /// Where the unit of a measured amount starting at word k is, or nil (backends.DisfluencyPlan._measured_amount).
  private func measuredAmount(_ k: Int, approximator: Bool = true) -> Int? {
    if k >= bareTokens.count || (k > 0 && marks[k - 1]) { return nil }
    func amountWord(_ w: PyStr) -> Bool {
      (onesValue[w] != nil && w != "oh".py) || tensValue[w] != nil || scalesValue[w] != nil || w == "hundred".py
        || w == "dozen".py
    }
    let word = bareTokens[k]
    let number = likeNumber(tokens[k])
    if number && tokens[k].contains(where: { "$\u{00a3}\u{20ac}%".unicodeScalars.contains($0) }) { return k }
    let starts = number || amountWord(word)
      || ((word == "a".py || word == "an".py) && !marks[k] && k + 1 < bareTokens.count
        && (scalesValue[bareTokens[k + 1]] != nil || bareTokens[k + 1] == "hundred".py || bareTokens[k + 1] == "dozen".py))
    if !starts {
      return approximator && likeApproximators.contains(word) && !marks[k] ? measuredAmount(k + 1, approximator: false) : nil
    }
    var end = k  // the amount's last word, then the word after it must be a measure
    while end + 1 < bareTokens.count && !marks[end]
      && (amountWord(bareTokens[end + 1]) || likeRun.contains(bareTokens[end + 1]) || likeNumber(tokens[end + 1]))
    {
      end += 1
    }
    if marks[end] || end + 1 >= bareTokens.count || !likeMeasures.contains(bareTokens[end + 1]) { return nil }
    return end + 1
  }

  /// Runs of filler phrases, each one a filler where it stands.
  private func fillers() -> Set<[Int]> {
    var spans: Set<[Int]> = []
    for start in bareTokens.indices {
      var at = start
      while let p = fillerAt(at), isFiller(p, at) {
        at += p.count
        spans.insert([start, at])
      }
    }
    return spans
  }

  /// Whether bareTokens[a..<b] are all words and not only filler phrases, which `fillers` decides.
  private func plain(_ a: Int, _ b: Int) -> Bool {
    let stretch = Array(bareTokens[a..<b])
    return !stretch.contains(where: \.isEmpty) && phrasesOnly(stretch, fillerPhrases) == nil
  }

  /// Restarts (backends.DisfluencyPlan._restarts).
  private mutating func restarts() -> Set<[Int]> {
    var spans: Set<[Int]> = []
    for a in bareTokens.indices {
      for b in (a + 1)...min(a + restartWords, bareTokens.count) {
        if ends[a..<b].contains(true) { break }
        if !plain(a, b) || inside.contains(a) || inside.contains(b) { continue }
        // fillers aside, where they are fillers: "do you know, do they" is two questions
        let core = (a..<b).filter { !restartFillers.contains($0) }.map { bareTokens[$0] }
        if after[b] == nil { after[b] = (b..<bareTokens.count).filter { !restartFillers.contains($0) }.map { bareTokens[$0] } }
        let next = after[b]!
        let broken =
          core.count <= restartOpeningWords && !core.isEmpty && !marks[b - 1]
          && (brokenOff.contains(core[core.count - 1])
            || (core.count == 2 && questionOpeners.contains(core[0]) && pronouns.contains(core[1])))
        if !core.isEmpty
          && (Array(next.prefix(core.count)) == core
            || (broken && Array(next.prefix(1)) == Array(core.prefix(1)))
            || (broken && core.count >= 2 && Array(next.dropFirst().prefix(core.count - 1)) == Array(core.dropFirst()))
            || (core.count == 1 && pronouns.contains(core[0]) && next.first.map(pronouns.contains) == true))
        {
          spans.insert([a, b])
        }
      }
    }
    return spans
  }

  /// Retractions ending in their correction cue (backends.DisfluencyPlan._retractions).
  private func retractions() -> Set<[Int]> {
    let n = bareTokens.count
    let cuesAt: [[(cue: [PyStr], end: Int)]] = bareTokens.indices.map { i in
      guard i > 0 else { return [] }
      return correctionCues.compactMap { cue in
        let end = i + cue.count
        guard end <= n, Array(bareTokens[i..<end]) == cue, strongCues.contains(cue) || marks[i - 1] || marks[end - 1]
        else { return nil }
        return (cue, end)
      }
    }
    var spans: Set<[Int]> = []
    for a in 0..<n {
      guard a + 2 <= min(a + retractedWords, n) else { continue }
      for e in (a + 2)...min(a + retractedWords, n) {
        if !plain(a, e) { continue }
        var found: (i: Int, cue: [PyStr], end: Int)?
        search: for i in (a + 1)..<e {
          for c in cuesAt[i] where c.end <= e {
            found = (i, c.cue, c.end)
            break search
          }
        }
        if let found, found.end == e,
          corrects(Array(bareTokens[a..<found.i]), Array(bareTokens[e..<min(e + retractedWords, n)]), found.cue)
        {
          spans.insert([a, e])
        }
      }
    }
    return spans
  }

  /// `spans` and every stretch whose leaving out leaves the same words as one of them.
  /// Whether the word at k is, or is part of, a filler phrase.
  /// Whether the word at k is part of a filler phrase that is a filler where it stands.
  private func fillerWord(_ k: Int) -> Bool { fillerWords.contains(k) }

  /// The first index from k, stepping by `step`, whose word is not part of a filler phrase.
  private func content(_ start: Int, _ step: Int) -> Int? {
    var k = start
    while k >= 0 && k < bareTokens.count {
      if !bareTokens[k].isEmpty && !fillerWord(k) { return k }
      k += step
    }
    return nil
  }

  /// The word a restart a..<b repeats (backends.DisfluencyPlan._witness).
  private func witnessOf(_ a: Int, _ b: Int) -> Int? {
    guard let first = content(a, 1), first < b else { return nil }
    let after = content(b, 1), before = content(a - 1, -1)
    if let after, bareTokens[after] == bareTokens[first] { return after }
    if let before, bareTokens[before] == bareTokens[first] { return before }
    return after
  }

  private func sameWords(_ spans: Set<[Int]>) -> Set<[Int]> {
    var out: Set<[Int]> = []
    for span in spans {
      let (a, b) = (span[0], span[1])
      out.insert(span)
      var t = 0
      while b + t < bareTokens.count && bareTokens[a + t] == bareTokens[b + t] && !bareTokens[b + t].isEmpty {
        t += 1
        out.insert([a + t, b + t])
      }
      t = 0
      while a - t > 0 && bareTokens[a - t - 1] == bareTokens[b - t - 1] && !bareTokens[a - t - 1].isEmpty {
        t += 1
        out.insert([a - t, b - t])
      }
    }
    return out
  }

  /// The amount said in raw words i..<e, fillers aside, as (negative, digits), or nil
  /// (backends.DisfluencyPlan._amount).
  func amount(_ i: Int, _ e: Int) -> (negative: Bool, digits: PyStr)? {
    let idx = (i..<e).filter { !fillerWord($0) }
    // it never runs past punctuation: "Order twenty. Five bucks each" is two amounts
    guard let first = idx.first, first == i, !marks[i..<e].contains(true) else { return nil }
    var said = idx.map { Py.lower(stripTrailing(tokens[$0])).filter { $0 != "," } }
    var words = idx.map { bareTokens[$0] }
    let negative = words[0] == "minus".py || said[0].first == "-"
    if said[0].first == "-" {
      said[0] = Array(said[0].dropFirst())
    } else if negative {
      (said, words) = (Array(said.dropFirst()), Array(words.dropFirst()))
    }
    if words.isEmpty { return nil }
    if said.count == 1, let lead = said[0].first, isASCIIDigit(lead), said[0].allSatisfy({ isASCIIDigit($0) || $0 == "." }) {
      return (negative, said[0])
    }
    return spokenAmount(words).map { (negative, $0) }
  }

  /// Whether `written` is raw words i1..<i2, the whole amount said before a slang unit (amountStart) and the
  /// unit, written in one of the unit's forms with the same number (backends.DisfluencyPlan.unit).
  func unit(_ i1: Int, _ i2: Int, _ written: ArraySlice<PyStr>) -> Bool {
    guard let forms = unitForms[bareTokens[i2 - 1]], amountStart[i2 - 1] == i1, (1...2).contains(written.count),
      let said = amount(i1, i2 - 1)
    else { return false }
    var text = Array(written.map { Py.lower(stripTrailing($0)).filter { $0 != "," } }.joined(separator: [" "]))
    if said.negative {  // "minus forty bucks" -> "-$40"
      guard text.first == "-" else { return false }
      text.removeFirst()
    }
    return showsAmount(text, forms, said.digits)
  }

  /// Whether `written` is one word, raw words i1..<i2 joined up (spokenSymbolsJoined).
  func joined(_ i1: Int, _ i2: Int, _ written: ArraySlice<PyStr>) -> Bool {
    written.count == 1 && spokenSymbolsJoined(Array(tokens[i1..<i2]), written[written.startIndex])
  }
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

/// Whether the one written token `written` is the raw tokens `spoken` joined up, each spoken symbol written
/// as its symbol in its place; between two words said apart only a hyphen or an underscore may be added,
/// and an apostrophe said may go but none may be added (backends.spoken_symbols_joined, whose regex this
/// matches step by step).
func spokenSymbolsJoined(_ spoken: [PyStr], _ written: PyStr) -> Bool {
  if [bare(written)] == spoken.map({ bare($0) }) { return false }
  // only names and code: a symbol said or written, an inner capital or letters beside digits
  if !spoken.contains(where: { symbolFor[bare($0)] != nil }) && !codeLike(written) { return false }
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
  let text = writtenForm(written)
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

/// Words a number written in digits can stand for ("twenty five percent" -> "25%").
let numberWords: Set<PyStr> = Set(
  ("zero oh one two three four five six seven eight nine ten eleven twelve thirteen fourteen "
    + "fifteen sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty "
    + "ninety hundred thousand million billion trillion point and a percent per cent first second "
    + "third fourth fifth sixth seventh eighth ninth tenth half quarter minus dollars dollar pounds "
    + "pound euros euro cents pence o'clock am pm number").split(separator: " ").map { String($0).py })

private let trailingMarks: Set<Unicode.Scalar> = [".", ",", ";", ":", "!", "?", "…"]
private let endMarks: Set<Unicode.Scalar> = [".", "!", "?", "…"]
private let sentenceEndClosing: Set<Unicode.Scalar> = ["\"", "'", "”", "’", ")", "]"]

private func endsSentence(_ token: PyStr) -> Bool {
  var i = token.count
  while i > 0 && sentenceEndClosing.contains(token[i - 1]) { i -= 1 }
  return i > 0 && endMarks.contains(token[i - 1])
}
private let softLetters: Set<Unicode.Scalar> = ["a", "e", "i", "o", "u", "h", "w", "y", "'"]

/// `_bare`: the token without anything but word characters and apostrophes, lowercased.
func bare(_ token: PyStr) -> PyStr { Py.lower(token.filter { Py.isWord($0) || $0 == "'" }) }

func bare(_ token: String) -> PyStr { bare(token.py) }

private let numberLeading: Set<Unicode.Scalar> = ["\"", "'", "\u{201c}", "\u{2018}", "(", "["]
private let numberTrailing: Set<Unicode.Scalar> = [
  ".", ",", ";", ":", "!", "?", "\u{2026}", "\"", "'", "\u{201d}", "\u{2019}", ")", "]",
]

/// The token without the punctuation around it (backends._NUMBER_EDGES).
private func numberCore(_ token: PyStr) -> PyStr {
  var lo = 0, hi = token.count
  while lo < hi && numberLeading.contains(token[lo]) { lo += 1 }
  while hi > lo && numberTrailing.contains(token[hi - 1]) { hi -= 1 }
  return Array(token[lo..<hi])
}

/// The words beside a number that change what it says, and the sign a number written in digits must carry for
/// each to go (backends.UNIT_SIGNS, #315).
let unitSigns: [PyStr: Unicode.Scalar] = [
  "percent".py: "%", "dollars".py: "$", "dollar".py: "$", "pounds".py: "\u{00a3}", "pound".py: "\u{00a3}",
  "euros".py: "\u{20ac}", "euro".py: "\u{20ac}",
]

/// The signs a word for the minor unit of money may become (backends.MINOR_UNIT_SIGNS).
let minorUnitSigns: [PyStr: Set<Unicode.Scalar>] = [
  "cents".py: ["\u{00a2}", "$", "\u{20ac}"], "cent".py: ["\u{00a2}", "$", "\u{20ac}"], "pence".py: ["\u{00a3}"],
]

/// What the guard compares a token by: its bare word, but a token with a digit keeps its signs, so "1.5" never
/// matches "15"; a hyphen after a letter is no minus and goes ("GPT-4" is "gpt4"; backends._match_key, #315).
func matchKey(_ token: PyStr) -> PyStr {
  guard token.contains(where: Py.isDigit) else { return bare(token) }
  let core = numberCore(token)
  var out: PyStr = []
  for (k, c) in core.enumerated() where !((c == "-" || c == "\u{2212}") && k > 0 && isASCIILetter(core[k - 1])) {
    out.append(c)
  }
  return Py.lower(out)
}

/// Whether `text` is digits with at most one decimal part ("53", "1.5"; backends._PLAIN_NUMBER).
private func isPlainNumber(_ text: PyStr) -> Bool {
  let parts = text.split(separator: ".", omittingEmptySubsequences: false)
  return (1...2).contains(parts.count) && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(isASCIIDigit) }
}

/// A token that is a number in plain digits ("2,500." -> "2500"), or nil (backends._plain_number).
func plainNumber(_ token: PyStr) -> PyStr? {
  guard token.contains(where: Py.isDigit) else { return nil }
  let text = ungrouped(numberCore(token))
  return isPlainNumber(text) ? text : nil
}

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
/// With `disfluencies` (#253) what the cleanup may also do is worked out from `raw` alone (DisfluencyPlan,
/// #255): a dropped stretch goes when the plan marks it droppable, and a changed stretch, with up to
/// templateReach kept words either side, stays when it can be cut into pieces that are each a marked stretch
/// written as nothing, a word kept, or a form compiled from that piece's raw words (writtenAs).
public func keepSpokenWords(
  raw: String, clean: String, vocabulary: [String] = [], disfluencies: Bool = false
) -> (text: String, counts: SpokenWordCounts) {
  let allowed = Set(vocabulary.flatMap { Py.split($0.py) }.map { bare($0) })
  let rawTokens = Py.split(raw.py), cleanTokens = Py.split(clean.py)
  let rawBare = rawTokens.map { bare($0) }
  let rawKeys = rawTokens.map { matchKey($0) }, cleanKeys = cleanTokens.map { matchKey($0) }
  let rawNumbers = rawTokens.map { plainNumber($0) }
  let plan = disfluencies ? DisfluencyPlan(rawTokens) : nil
  var out: [PyStr] = []
  var counts = SpokenWordCounts()

  func number(_ token: PyStr) -> Bool { token.contains { Py.isDigit($0) } }

  /// A word the cleanup may write: a number in digits or a dictionary word.
  func license(_ token: PyStr) -> Bool { number(token) || allowed.contains(bare(token)) }

  /// With `disfluencies`, whether `token` is a written unit standing for a slang unit said in `spoken`, which
  /// the peeling below leaves for writtenAs.
  func unitFor(_ token: PyStr, _ spoken: ArraySlice<PyStr>) -> Bool {
    let b = bare(token)
    return disfluencies && writtenUnits.contains(b) && spoken.contains { unitWritten[$0] == b }
  }

  func trailing(_ token: PyStr) -> PyStr? { Py.trailingRun(token, of: trailingMarks)?.run }

  let rawMarks = rawTokens.map { trailing($0) != nil }
  let reader = AmountReader()

  /// The runs of amount words said in raw words i1..<i2, each a list of their indices: fillers inside a run are
  /// passed over, and punctuation, any other word or one in `skip` ends it (keep_spoken_words.runs_in).
  /// A number the dictation has in plain digits is a run of its own unless written as it is (in `skipKeys`, #315).
  func runsIn(_ i1: Int, _ i2: Int, _ skip: Set<PyStr>, _ skipKeys: Set<PyStr> = []) -> [[Int]] {
    var runs: [[Int]] = [], run: [Int] = []
    for i in i1..<max(i1, i2) {
      let w = rawBare[i]
      if rawNumbers[i] != nil {
        if !run.isEmpty {
          runs.append(run)
          run = []
        }
        if !skipKeys.contains(rawKeys[i]) { runs.append([i]) }
        continue
      }
      if amountWords.contains(w) && !skip.contains(w) {
        run.append(i)
      } else if !casualDroppable.contains(w) && !run.isEmpty {
        runs.append(run)
        run = []
      }
      if rawMarks[i] && !run.isEmpty {
        runs.append(run)
        run = []
      }
    }
    return run.isEmpty ? runs : runs + [run]
  }

  func amountWordsOf(_ run: [Int]) -> [PyStr] { run.map { rawNumbers[$0] ?? rawBare[$0] } }

  let amountRuns = runsIn(0, rawTokens.count, [])

  /// Whether raw position `at` falls inside an amount said (keep_spoken_words.cuts).
  func cuts(_ at: Int) -> Bool {
    amountRuns.contains { run in
      let before = run.filter { $0 < at }.count
      return before > 0 && before < run.count && reader.crosses(amountWordsOf(run)[...], before)
    }
  }

  /// Whether the numbers written in digits in `tokens` say the amounts said in raw words i1..<i2
  /// (keep_spoken_words.amounts_said, #258).
  func amountsSaid(_ tokens: ArraySlice<PyStr>, _ i1: Int, _ i2: Int, repeats: Bool, apart: Bool) -> Bool {
    let spoken = Set(rawKeys[i1..<i2]), writtenBare = Set(tokens.map { bare($0) })
    let writtenKeys = Set(tokens.map { matchKey($0) })
    var written: [WrittenNumber] = []
    for t in tokens where t.contains(where: Py.isDigit) && !spoken.contains(matchKey(t)) {
      guard let found = writtenNumbers(t, allowWords: allowed.contains(bare(t))) else { return false }
      written += found
    }
    if apart && (cuts(i1) || cuts(i2)) { return false }
    var runs: [(variants: [(words: [PyStr], second: SecondWord)], minus: Bool, cents: CentsWord, clock: Bool)] = []
    let said = runsIn(i1, i2, writtenBare, writtenKeys)
    for run in said {
      // "second" at the end is "two" before an ordinal suffix ("22nd") or the unit of time before a seconds suffix
      // ("20s"); read as time, the amount before it ends on a number ("first and second" is no "1st")
      var spans: [([Int], SecondWord)] = [(run, .none)]
      if rawBare[run[run.count - 1]] == "second".py {
        var unit = Array(run.dropLast())
        while let last = unit.last, rawBare[last] == "and".py { unit.removeLast() }
        spans = [(run, .ordinal)] + (unit.isEmpty ? [] : [(unit, .unit)])
      }
      var variants: [(words: [PyStr], second: SecondWord)] = []
      for (span, second) in spans {
        var readings = [span]
        if repeats {  // as `unwritten` below: a repeat of the word before, or of a kept word after
          readings.append(span.filter { i in
            !((i > 0 && rawBare[i - 1] == rawBare[i])
              || (i == i2 - 1 && i + 1 < rawBare.count && rawBare[i + 1] == rawBare[i]))
          })
        }
        for reading in readings {
          let words = amountWordsOf(reading)
          if !variants.contains(where: { $0.words == words && $0.second == second }) { variants.append((words, second)) }
        }
      }
      // "minus" said in this stretch and not written makes the first number negative
      let before = (i1..<max(i1, run[0])).reversed().first { !casualDroppable.contains(rawBare[$0]) }
      let next = ((run[run.count - 1] + 1)..<max(run[run.count - 1] + 1, rawBare.count))
        .first { !casualDroppable.contains(rawBare[$0]) }
      let after = next.map { rawBare[$0] } ?? []
      // "cents" left out by the cleanup lies in this stretch and is not written
      let cents: CentsWord = after != "cents".py && after != "cent".py && after != "pence".py
        ? .none : (next! < i2 && !writtenBare.contains(after) ? .dropped : .kept)
      runs.append((variants, before.map { rawBare[$0] == "minus".py } == true && !writtenBare.contains("minus".py),
        cents, after == "o'clock".py || after == "am".py || after == "pm".py))
    }
    // a whole amount and its cents joined by a unit of money said, not written, may be one number
    var compounds: [Int: PyStr] = [:]
    for (r, (a, b)) in zip(said, said.dropFirst()).enumerated() {
      let between = ((a[a.count - 1] + 1)..<b[0]).filter { !casualDroppable.contains(rawBare[$0]) }
      let next = ((b[b.count - 1] + 1)..<max(b[b.count - 1] + 1, rawBare.count)).first { !casualDroppable.contains(rawBare[$0]) }
      let unit = next.map { rawBare[$0] } ?? []
      // never a total in the major unit beside "cents" kept ("$1.50 cents")
      // the second amount is cents: "cents" or "pence" after it that the cleanup drops, or nothing more said in
      // its sentence ("one dollar fifty."), never "one dollar and fifty employees"
      let centsSaid = ((unit == "cents".py || unit == "cent".py || unit == "pence".py) && next! < i2 && !writtenBare.contains(unit))
        || next == nil || rawMarks[b[b.count - 1]]
      let centsWords = rawBare[b[0]] == "and".py ? Array(amountWordsOf(b).dropFirst()) : amountWordsOf(b)
      guard between.count == 1, moneyWords.contains(rawBare[between[0]]), !writtenBare.contains(rawBare[between[0]]),
        centsSaid,
        !rawMarks[a[a.count - 1]], !rawMarks[between[0]], !runs[r].minus,
        let whole = reader.pieceAmount(amountWordsOf(a)[...]), !whole.contains("."),
        let part = reader.amount(centsWords[...]), !part.contains("."), let cents = Int(String(py: part)), cents < 100
      else { continue }
      compounds[r] = canonicalNumber(whole + ["."] + (part.count < 2 ? ["0"] : []) + part)
    }
    return reader.numbersSaid(runs, written, compounds)
  }

  /// Each written word licensed or said in this stretch, at least one licensed, and each word said there
  /// written or a number word unless a dictionary word replaced it; numbers written in digits say the amounts
  /// said (amountsSaid).
  func licensed(_ tokens: ArraySlice<PyStr>, _ i1: Int, _ i2: Int, repeats: Bool = true, apart: Bool = false) -> Bool {
    let written = Set(tokens.map { bare($0) })
    let spoken = Set(rawBare[i1..<i2])
    let digits = tokens.contains(where: number)
    if digits && !amountsSaid(tokens, i1, i2, repeats: repeats, apart: apart) { return false }
    let signs = Array(tokens.joined())

    /// Whether number word raw[i], gone, is written with the numbers in `tokens`: a unit or sign that changes the
    /// amount must be (keep_spoken_words.licensed.carried, #315).
    func carried(_ i: Int) -> Bool {
      let w = rawBare[i]
      let per = i > 0 && rawBare[i - 1] == "per".py
      if w == "percent".py || (w == "cent".py && per) { return signs.contains("%") }
      if let sign = unitSigns[w] { return signs.contains(sign) }
      if let allowed = minorUnitSigns[w] { return signs.contains { allowed.contains($0) } }
      if w == "minus".py {
        return tokens.contains { t in (writtenNumbers(t, allowWords: true) ?? []).contains { $0.negative } }
      }
      if w == "am".py || w == "pm".py {
        return tokens.contains { t in number(t) && bare(t).count >= w.count && Array(bare(t).suffix(w.count)) == w }
      }
      if w == "o'clock".py { return tokens.contains { number($0) && $0.contains(":") } }
      return true
    }

    let unwritten = (i1..<i2).map { rawBare[$0] }.enumerated().compactMap { offset, w -> PyStr? in
      let i = i1 + offset
      let accounted =
        written.contains(w)
        || (digits && numberWords.contains(w) && carried(i))
        || (digits && rawNumbers[i] != nil)  // read as an amount by amountsSaid
        || casualDroppable.contains(w)
        || (repeats && i > 0 && rawBare[i - 1] == w)
        || (repeats && i == i2 - 1 && i + 1 < rawBare.count && rawBare[i + 1] == w)
      return accounted ? nil : w
    }
    let swapped = tokens.compactMap { t -> PyStr? in
      let b = bare(t)
      return allowed.contains(b) && !spoken.contains(b) && (!number(t) || b.contains(where: Py.isAlpha)) ? b : nil
    }

    func pairsUp() -> Bool {
      swapped.count == unwritten.count && zip(unwritten, swapped).allSatisfy { soundsAlike($0, $1) }
    }

    return tokens.allSatisfy { license($0) || spoken.contains(bare($0)) }
      && tokens.contains(where: license)
      && pairsUp()
  }

  /// `word` capitalised when the cleaned word it replaces starts the text or follows a sentence end (`.`, `!`, `?`, `…`).
  func cased(_ word: PyStr, like: PyStr, prev: PyStr = []) -> PyStr {
    guard prev.isEmpty || endsSentence(prev),
      let l = like.first, Py.isUpper(l), let w = word.first, Py.isLower(w)
    else { return word }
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

  var banned: Set<[Int]> = []  // restarts whose witness also went (see the loop below)
  var taken: [[Int]] = []  // the marked stretches let go so far
  var bannedJoins: Set<[Int]> = []  // "@" joins that left their address's dot outside
  var takenJoins: [[Int]] = []  // the raw spans written as one joined word so far

  /// With `disfluencies`, the marked stretches clean words j1..<j2 leave out when they are raw words i1..<i2
  /// cut into pieces in order, or nil when they are not: each a stretch the plan marks droppable written as
  /// nothing (never two back to back), a word kept as said, or a form compiled from the piece's raw words:
  /// spoken symbols joined into one word (one with a word in it not ending on a spoken symbol, nor starting on
  /// one right after another such join), an amount with its slang unit, or numbers in digits and dictionary
  /// words `licensed` lets the cleanup write for them; at least one piece is not a word kept
  /// (backends.keep_spoken_words.written_as).
  func writtenAs(_ i1: Int, _ i2: Int, _ j1: Int, _ j2: Int) -> (letGo: [[Int]], joins: [[Int]])? {
    guard let plan, i2 - i1 <= templateWords, j2 - j1 <= templateWords else { return nil }
    var memo: [Int: Bool] = [:]

    func drops(_ i: Int) -> [Int] { (plan.dropsFrom[i] ?? []).filter { $0 <= i2 && !banned.contains([i, $0]) } }

    /// The pieces (end in raw, end in clean, a join) that can start at raw i and clean j.
    /// The pieces (end in raw, end in clean, the join they make: 0 none or a symbol alone, 2 one with "@", 3 one
    /// with a dot or underscore, else 1) that can start at raw i and clean j.
    func pieces(_ i: Int, _ j: Int, _ after: Int) -> [(e: Int, f: Int, join: Int)] {
      var found: [(e: Int, f: Int, join: Int)] = []
      let joined = i > 0 && plan.marks[i - 1] ? 0 : after  // punctuation ends a run of joins
      guard i + 1 <= min(i2, i + joinWords) else { return found }
      for e in (i + 1)...min(i2, i + joinWords) {
        let last = min(j2, j + e - i, j + pieceWritten)
        guard j + 1 <= last else { continue }
        for f in (j + 1)...last {
          let written = cleanTokens[j..<f]
          // a symbol written on its own ("legal / 2025") may stand anywhere
          let worded = (i..<e).contains { symbolFor[rawBare[$0]] == nil }
          let glued = Set((i..<e).map { rawBare[$0] }).intersection(glueSymbols)
          if f == j + 1 && plan.joined(i, e, written)
            && !(worded && glueSymbols.contains(rawBare[e - 1]) && e < rawBare.count)
            && !(worded && joined > 0 && joiningSymbols.contains(rawBare[i]))
            // nor goes on an address after a space: "jane@acme corp.com"
            && !(worded && joined == 2 && !glued.isEmpty && !glued.contains("at".py))
            // ... or before it: "jane.doe smith@acme.com"
            && !(worded && joined == 3 && glued.contains("at".py))
            && !bannedJoins.contains([i, e])
            // "@" never starts a joined word after a word: "jo @brightline.co"
            && !(worded && rawBare[i] == "at".py && i > 0 && symbolFor[rawBare[i - 1]] == nil)
            // nor stands alone between two words: "jo @ brightline.co"
            && !(!worded && (i..<e).contains { glueSymbols.contains(rawBare[$0]) } && i > 0 && e < rawBare.count
              && !rawBare[i - 1].isEmpty && symbolFor[rawBare[i - 1]] == nil
              && !rawBare[e].isEmpty && symbolFor[rawBare[e]] == nil)
          {
            found.append((e, f, worded ? (glued.contains("at".py) ? 2 : glued.isEmpty ? 1 : 3) : 0))
          } else if e - i <= pieceWords
            // a repeat is not covered here: the plan's drops decide restarts
            && (plan.unit(i, e, written) || (written.allSatisfy(license) && licensed(written, i, e, repeats: false, apart: true)))
          {
            found.append((e, f, 0))
          }
        }
      }
      return found
    }

    func fits(_ i: Int, _ j: Int, _ changed: Bool, _ dropped: Bool, _ joined: Int) -> Bool {
      if i == i2 { return j == j2 && changed }
      let key = (((i * (j2 + 1) + j) * 2 + (changed ? 1 : 0)) * 2 + (dropped ? 1 : 0)) * 4 + joined
      if let known = memo[key] { return known }
      var ok = j < j2 && rawKeys[i] == cleanKeys[j] && fits(i + 1, j + 1, changed, false, 0)
      if !ok && !dropped { ok = drops(i).contains { fits($0, j, true, true, joined) } }
      if !ok { ok = pieces(i, j, joined).contains { fits($0.e, $0.f, true, false, $0.join) } }
      memo[key] = ok
      return ok
    }

    guard fits(i1, j1, false, false, 0) else { return nil }
    var letGo: [[Int]] = [], joins: [[Int]] = [], i = i1, j = j1, changed = false, dropped = false, joined = 0
    while i < i2 {  // the way fits found, for the stretches it leaves out
      if j < j2 && rawKeys[i] == cleanKeys[j] && fits(i + 1, j + 1, changed, false, 0) {
        (i, j, dropped, joined) = (i + 1, j + 1, false, 0)
        continue
      }
      if !dropped, let e = drops(i).first(where: { fits($0, j, true, true, joined) }) {
        letGo.append([i, e])  // a join before the stretch still counts after it
        (i, changed, dropped) = (e, true, true)
        continue
      }
      let piece = pieces(i, j, joined).first { fits($0.e, $0.f, true, false, $0.join) }!
      if piece.join > 0 { joins.append([i, piece.e]) }
      (i, j, joined, changed, dropped) = (piece.e, piece.f, piece.join, true, false)
    }
    return (letGo, joins)
  }

  let opcodes = SequenceMatcher(a: rawKeys, b: cleanKeys, autojunk: false).opcodes()

  /// Opcode `at` with up to templateReach words of the kept stretches either side, and with `hops`, past a
  /// kept stretch that short, the change beyond it too (backends.keep_spoken_words.window).
  func window(_ at: Int, _ hops: Int) -> (Int, Int, Int, Int) {
    var (i1, i2, j1, j2) = (opcodes[at].i1, opcodes[at].i2, opcodes[at].j1, opcodes[at].j2)
    for step in [-1, 1] {
      var k = at + step, left = hops
      while k >= 0 && k < opcodes.count && opcodes[k].tag == .equal {
        let eq = opcodes[k]
        let take = min(templateReach, eq.i2 - eq.i1)
        if step < 0 { (i1, j1) = (eq.i2 - take, eq.j2 - take) } else { (i2, j2) = (eq.i1 + take, eq.j1 + take) }
        if take < eq.i2 - eq.i1 || left == 0 || k + step < 0 || k + step >= opcodes.count { break }
        let change = opcodes[k + step]  // a change, as opcodes alternate
        if step < 0 { (i1, j1) = (change.i1, change.j1) } else { (i2, j2) = (change.i2, change.j2) }
        (k, left) = (k + 2 * step, left - 1)
      }
    }
    return (i1, i2, j1, j2)
  }

  /// writtenAs for opcode `at` in its window, or failing that in the window one change wider.
  func templated(_ at: Int) -> Bool {
    for hops in [0, 1] {
      let (i1, i2, j1, j2) = window(at, hops)
      if let found = writtenAs(i1, i2, j1, j2) {
        taken += found.letGo
        takenJoins += found.joins
        return true
      }
    }
    return false
  }

  func keptAs(_ i1: Int, _ i2: Int, _ j1: Int, _ j2: Int) -> Bool {
    guard let found = writtenAs(i1, i2, j1, j2) else { return false }
    taken += found.letGo
    takenJoins += found.joins
    return true
  }

  func droppedWhole(_ i1: Int, _ i2: Int) -> Bool {
    guard plan!.drops.contains([i1, i2]) && !banned.contains([i1, i2]) else { return false }
    taken.append([i1, i2])
    return true
  }

  /// Keep, revert or put back each opcode's words into `out`, counting in `counts`.
  func guardOpcodes() {
    for (at, op) in opcodes.enumerated() {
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

      case .replace where disfluencies && templated(at):
        out.append(contentsOf: cleanTokens[j1..<j2])

      case .replace:
        // peel word-for-word edits off both ends ("says twenty five" -> "said 25": "says" comes back, "25"
        // stays), then keep or revert what is left
        var head: [PyStr] = [], tail: [PyStr] = []
        var pending: PyStr = []  // punctuation of a peeled word, for the end of what comes back
        let stretch = rawBare[i1..<i2]
        while i1 < i2 && j1 < j2 && !number(rawTokens[i1]) && !(license(cleanTokens[j1]) || unitFor(cleanTokens[j1], stretch)) {
          let mark = trailing(cleanTokens[j1])
          if !head.isEmpty && !pending.isEmpty {
            head[head.count - 1] += pending
            pending = []
          }
          let prev = head.last ?? out.last ?? []
          head.append(cased(rawTokens[i1], like: cleanTokens[j1], prev: prev))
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
          if j1 < j2 && (licensed(cleanTokens[j1..<j2], i1, i2) || (disfluencies && keptAs(i1, i2, j1, j2))) {
            out.append(contentsOf: cleanTokens[j1..<j2])
          } else if i1 < i2 {
            let mark = j1 < j2 && tail.isEmpty ? trailing(cleanTokens[j2 - 1]) : nil
            var words = Array(rawTokens[i1..<i2])
            if j1 < j2 { words[0] = cased(words[0], like: cleanTokens[j1], prev: out.last ?? []) }
            putBack(words, mark ?? pending)
            counts.reverted += i2 - i1
          }
        }
        out.append(contentsOf: tail)
        counts.reverted += head.count + tail.count

      case .delete where disfluencies && (droppedWhole(i1, i2) || templated(at)):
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
  }

  while true {
    out = []
    counts = SpokenWordCounts()
    taken = []
    takenJoins = []
    guardOpcodes()
    // a restart goes only while the word it repeats stays; one whose witness went too comes back, and the
    // opcodes are guarded again
    let gone = Set(taken.flatMap { $0[0]..<$0[1] })
    let lost = Set(taken.filter { span in plan?.witness[span].map(gone.contains) == true }).subtracting(banned)
    // ... as does an "@" written without the rest of its address ("jane@acme research corp.com")
    let split = Set(takenJoins.filter { join in
      (plan?.addressHead ?? [:]).contains { g, h in (join[0]..<join[1]).contains(h) && !(join[0]..<join[1]).contains(g) }
    }).subtracting(bannedJoins)
    if lost.isEmpty && split.isEmpty { return (out.map { String(py: $0) }.joined(separator: " "), counts) }
    banned.formUnion(lost)
    bannedJoins.formUnion(split)
  }
}
