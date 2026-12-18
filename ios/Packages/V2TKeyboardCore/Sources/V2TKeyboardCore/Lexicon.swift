import Foundation

/// A read-only word list in the `.v2tlex` format written by ios/tools/build_lexicons.py, memory-mapped so its
/// pages are clean and file-backed rather than counted against the keyboard extension's memory limit.
///
/// Entries are sorted by their folded key (lowercase a-z only: accents and ñ fold to the base letter,
/// apostrophes and hyphens drop), so every word a typist could mean by a run of letter keys sits in one
/// contiguous range, and a prefix is a binary search.
public final class Lexicon: @unchecked Sendable {
  public let language: String
  public let count: Int
  private let data: Data
  private let keyOffsets: Int, wordOffsets: Int, freqs: Int, keyBlob: Int, wordBlob: Int

  public struct FormatError: Error, CustomStringConvertible {
    public let description: String
  }

  public convenience init(contentsOf url: URL, language: String) throws {
    try self.init(data: Data(contentsOf: url, options: .alwaysMapped), language: language)
  }

  public init(data: Data, language: String) throws {
    guard data.count >= 20, data.prefix(4) == Data("V2TL".utf8) else { throw FormatError(description: "not a v2tlex file") }
    func u32(_ at: Int) -> Int { Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt32.self).littleEndian }) }
    let version = u32(4)
    guard version == 1 || version == 2 || version == 3 else { throw FormatError(description: "unsupported v2tlex version \(version)") }
    let n = u32(8), keyLen = u32(12), wordLen = u32(16)
    keyOffsets = 20
    wordOffsets = keyOffsets + 4 * (n + 1)
    freqs = wordOffsets + 4 * (n + 1)
    keyBlob = freqs + n
    wordBlob = keyBlob + keyLen
    let end = wordBlob + wordLen
    // version 2+ appends the bigram section: "BIGR" u32 pairs, u32 prev[], u32 next[], u8 cost[], u8 lift[]
    var pairs = 0
    var bigrEnd = end
    if version >= 2 {
      guard end + 8 <= data.count, data[data.startIndex + end..<data.startIndex + end + 4] == Data("BIGR".utf8) else {
        throw FormatError(description: "v2tlex bigram section missing")
      }
      pairs = u32(end + 4)
      bigrEnd = end + 8 + 10 * pairs
      guard bigrEnd <= data.count else { throw FormatError(description: "v2tlex bigram size mismatch") }
    }
    // version 3 appends the context PMI section: "CTXT" u32 contexts, u32 c_pairs,
    // u32 prev[contexts], u32 offsets[contexts+1], u8 backoff[contexts], u32 next[c_pairs], i8 pmi[c_pairs]
    var cCount = 0, cPairs = 0, cPrev = bigrEnd, cOff = bigrEnd, cBack = bigrEnd, cNext = bigrEnd, cPMI = bigrEnd
    if version == 3 {
      guard bigrEnd + 12 <= data.count, data[data.startIndex + bigrEnd..<data.startIndex + bigrEnd + 4] == Data("CTXT".utf8) else {
        throw FormatError(description: "v2tlex context section missing")
      }
      cCount = u32(bigrEnd + 4)
      cPairs = u32(bigrEnd + 8)
      cPrev = bigrEnd + 12
      cOff = cPrev + 4 * cCount
      cBack = cOff + 4 * (cCount + 1)
      cNext = cBack + cCount
      cPMI = cNext + 4 * cPairs
      guard cPMI + cPairs == data.count else { throw FormatError(description: "v2tlex context size mismatch") }
      let lastOff = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cOff + 4 * cCount, as: UInt32.self).littleEndian })
      guard lastOff == cPairs else { throw FormatError(description: "v2tlex context offsets mismatch") }
    } else {
      guard bigrEnd == data.count else { throw FormatError(description: "v2tlex size mismatch") }
    }
    bigramCount = pairs
    bigramPrev = end + 8
    bigramNext = bigramPrev + 4 * pairs
    bigramCost = bigramNext + 4 * pairs
    bigramLift = bigramCost + pairs
    contextCount = cCount
    contextPairCount = cPairs
    ctxPrev = cPrev
    ctxOffsets = cOff
    ctxBackoff = cBack
    ctxPairNext = cNext
    ctxPairPMI = cPMI
    self.data = data
    self.count = n
    self.language = language
  }

  // MARK: bigrams

  /// Entry pairs (word, a word that often follows it), from version 2+ files; 0 otherwise.
  public let bigramCount: Int
  private let bigramPrev: Int, bigramNext: Int, bigramCost: Int, bigramLift: Int
  /// Scored context bigrams (all seen pairs with signed PMI and per-context backoff), from version 3 files; 0 otherwise.
  public let contextCount: Int
  public let contextPairCount: Int
  private let ctxPrev: Int, ctxOffsets: Int, ctxBackoff: Int, ctxPairNext: Int, ctxPairPMI: Int
  static let sentenceStart = UInt32.max

  /// The sorted pair slice of one previous word in a version 3 lexicon's CTXT section.
  public struct ContextSlice: Equatable, Sendable {
    public let range: Range<Int>
    /// ln(gamma(prev)), at most 0: the PMI level of an unseen follower of this previous word.
    public let backoff: Double
  }

  /// Looks up the CTXT slice for `previous` (nil: start of a sentence). O(log contextCount), zero allocations.
  public func contextSlice(for previous: Int?) -> ContextSlice? {
    guard contextCount > 0 else { return nil }
    let key = previous.map(UInt32.init) ?? Self.sentenceStart
    func prev(_ k: Int) -> UInt32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: ctxPrev + 4 * k, as: UInt32.self).littleEndian } }
    var lo = 0, hi = contextCount
    while lo < hi { let mid = (lo + hi) / 2; if prev(mid) < key { lo = mid + 1 } else { hi = mid } }
    guard lo < contextCount, prev(lo) == key else { return nil }
    let start = offset(ctxOffsets, lo), end = offset(ctxOffsets, lo + 1)
    guard start <= end, end <= contextPairCount else { return nil }
    let backoff = -Double(data[data.startIndex + ctxBackoff + lo]) / 16
    return ContextSlice(range: start..<end, backoff: backoff)
  }

  /// Looks up `next` inside `slice` via O(log M) binary search. Returns the signed PMI (in nats) if seen, nil otherwise.
  public func contextPair(_ next: Int, in slice: ContextSlice) -> Double? {
    let key = UInt32(next)
    func entry(_ k: Int) -> UInt32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: ctxPairNext + 4 * k, as: UInt32.self).littleEndian } }
    var lo = slice.range.lowerBound, hi = slice.range.upperBound
    while lo < hi { let mid = (lo + hi) / 2; if entry(mid) < key { lo = mid + 1 } else { hi = mid } }
    guard lo < slice.range.upperBound, entry(lo) == key else { return nil }
    return Double(Int8(bitPattern: data[data.startIndex + ctxPairPMI + lo])) / 16
  }

  public struct Follower: Equatable, Sendable {
    /// The following word's entry.
    public let entry: Int
    /// ln P(word | previous word), at most 0.
    public let logProbability: Double
    /// ln(P(word | previous word) / P(word)), floored at 0: how much more likely the word is here than anywhere.
    public let lift: Double
  }

  /// The words that most often follow entry `previous` (nil: the start of a sentence), likeliest first.
  public func followers(of previous: Int?) -> [Follower] {
    guard bigramCount > 0 else { return [] }
    let key = previous.map(UInt32.init) ?? Self.sentenceStart
    func prev(_ k: Int) -> UInt32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: bigramPrev + 4 * k, as: UInt32.self).littleEndian } }
    var lo = 0, hi = bigramCount
    while lo < hi { let mid = (lo + hi) / 2; if prev(mid) < key { lo = mid + 1 } else { hi = mid } }
    var out: [Follower] = []
    var k = lo
    while k < bigramCount, prev(k) == key {
      let next = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: bigramNext + 4 * k, as: UInt32.self).littleEndian }
      let cost = Double(data[data.startIndex + bigramCost + k]) / 16, lift = Double(data[data.startIndex + bigramLift + k]) / 16
      out.append(Follower(entry: Int(next), logProbability: -cost, lift: lift))
      k += 1
    }
    return out
  }

  @inline(__always) private func offset(_ table: Int, _ i: Int) -> Int {
    data.withUnsafeBytes { at(table, i, $0) }
  }

  /// `offset` in bytes already open.
  @inline(__always) private func at(_ table: Int, _ i: Int, _ bytes: UnsafeRawBufferPointer) -> Int {
    Int(bytes.loadUnaligned(fromByteOffset: table + 4 * i, as: UInt32.self).littleEndian)
  }

  /// The folded key of entry `i` as raw bytes (a-z).
  @inline(__always) public func withKey<R>(_ i: Int, _ body: (UnsafeRawBufferPointer) -> R) -> R {
    let a = offset(keyOffsets, i), b = offset(keyOffsets, i + 1)
    return data.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[(keyBlob + a)..<(keyBlob + b)])) }
  }

  public func key(_ i: Int) -> String { withKey(i) { String(decoding: $0, as: UTF8.self) } }

  public func word(_ i: Int) -> String {
    let a = offset(wordOffsets, i), b = offset(wordOffsets, i + 1)
    return data.withUnsafeBytes { String(decoding: UnsafeRawBufferPointer(rebasing: $0[(wordBlob + a)..<(wordBlob + b)]), as: UTF8.self) }
  }

  /// 0-255; 0 means a valid word that is never suggested (offensive or very rare).
  public func frequency(_ i: Int) -> Int { Int(data[data.startIndex + freqs + i]) }

  public func keyLength(_ i: Int) -> Int { offset(keyOffsets, i + 1) - offset(keyOffsets, i) }

  /// Entries whose key starts with `prefix` (folded bytes), within `range`.
  public func prefixRange(_ prefix: [UInt8], in range: Range<Int>? = nil) -> Range<Int> {
    let r = range ?? 0..<count
    let lo = lowerBound(prefix, in: r, inclusiveOfPrefix: false)
    let hi = lowerBound(prefix, in: lo..<r.upperBound, inclusiveOfPrefix: true)
    return lo..<hi
  }

  /// The letters that follow `prefix` in `range` (whose entries all start with `prefix`), each with the range
  /// of entries it leads to: one binary search per letter that exists, rather than one per letter a-z.
  public func children(_ prefix: [UInt8], in range: Range<Int>) -> [(letter: UInt8, range: Range<Int>)] {
    let depth = prefix.count
    var lo = range.lowerBound
    while lo < range.upperBound, keyLength(lo) == depth { lo += 1 }  // the prefix itself sorts first
    var out: [(letter: UInt8, range: Range<Int>)] = []
    data.withUnsafeBytes { bytes in
      // every key from here on starts with the prefix and goes on past it, so its next letter alone orders them
      func letter(_ i: Int) -> UInt8 { bytes[keyBlob + at(keyOffsets, i, bytes) + depth] }
      while lo < range.upperBound {
        let b = letter(lo)
        var next = lo + 1, hi = range.upperBound
        while next < hi { let mid = (next + hi) / 2; if letter(mid) == b { next = mid + 1 } else { hi = mid } }
        out.append((b, lo..<next))
        lo = next
      }
    }
    return out
  }

  // Returning from numbers rebuilds the decoder for the current key positions, but the words grouped by
  // first and last letter never change. Keep one index per lexicon, independent of background prefix prep.
  private let swipeLock = NSLock()
  private var swipeIndex: [[Int32]]?

  func swipeBuckets() -> [[Int32]] {
    swipeLock.lock()
    defer { swipeLock.unlock() }
    if let swipeIndex { return swipeIndex }
    var buckets = [[Int32]](repeating: [], count: 26 * 26)
    for i in 0..<count where frequency(i) > 0 {
      let (f, l, n) = withKey(i) { k in (k.first ?? 0, k.last ?? 0, k.count) }
      guard n >= 2, (97...122).contains(f), (97...122).contains(l) else { continue }
      buckets[Int(f - 97) * 26 + Int(l - 97)].append(Int32(i))
    }
    swipeIndex = buckets
    return buckets
  }

  private let tableLock = NSLock()
  private var prefixTable: [[(Int, Int)]]?

  /// The three commonest words (entry, frequency) that start with a one- or two-letter `prefix` and go on past
  /// it, commonest first. Read from a table made of the whole list the first time it is asked for: those
  /// ranges run to thousands of entries, too many to scan at every key.
  public func commonest(after prefix: [UInt8]) -> [(Int, Int)] {
    guard (1...2).contains(prefix.count), prefix.allSatisfy({ (97...122).contains($0) }) else { return [] }
    let a = Int(prefix[0]) - 97
    return commonestTable()[prefix.count == 1 ? a : 26 + a * 26 + Int(prefix[1]) - 97]
  }

  /// Makes the table `commonest(after:)` reads. It takes the whole list, so a keyboard calls this off the main
  /// thread when it opens: left to the first word typed, it held up that word's second letter by about 20 ms.
  public func prepare() { _ = commonestTable() }

  private func commonestTable() -> [[(Int, Int)]] {
    tableLock.lock()
    defer { tableLock.unlock() }
    if let table = prefixTable { return table }
    let table = makePrefixTable()
    prefixTable = table
    return table
  }

  /// The commonest words of two letters or more (entry, frequency), commonest first: the best of each first letter.
  public func commonestWords(limit: Int = 3) -> [(Int, Int)] {
    let firsts = (UInt8(97)...UInt8(122)).flatMap { commonest(after: [$0]) }
    return Array(firsts.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.prefix(limit))
  }

  private func makePrefixTable() -> [[(Int, Int)]] {
    var table = [[(Int, Int)]](repeating: [], count: 26 + 26 * 26)
    func add(_ bucket: Int, _ i: Int, _ f: Int) {
      // among equally common words the earlier entry stays, as a scan in order keeps it
      guard table[bucket].count < 3 || f > table[bucket][2].1 else { return }
      let at = table[bucket].firstIndex { f > $0.1 } ?? table[bucket].count
      table[bucket].insert((i, f), at: at)
      if table[bucket].count > 3 { table[bucket].removeLast() }
    }
    data.withUnsafeBytes { bytes in
      for i in 0..<count {
        let f = Int(bytes[freqs + i])
        guard f > 0 else { continue }
        let start = at(keyOffsets, i, bytes), n = at(keyOffsets, i + 1, bytes) - start
        guard n > 1 else { continue }
        let a = Int(bytes[keyBlob + start]) - 97, b = Int(bytes[keyBlob + start + 1]) - 97
        guard (0..<26).contains(a) else { continue }
        add(a, i, f)
        if n > 2, (0..<26).contains(b) { add(26 + a * 26 + b, i, f) }
      }
    }
    return table
  }

  /// Entries whose key equals `key` exactly (several words can share one key: "como", "cómo").
  public func exactRange(_ key: [UInt8]) -> Range<Int> {
    let p = prefixRange(key)
    var end = p.lowerBound
    while end < p.upperBound, keyLength(end) == key.count { end += 1 }
    return p.lowerBound..<end
  }

  /// First index in `range` whose key compares >= `prefix` (or, when `inclusiveOfPrefix`, whose key does not
  /// start with `prefix` and compares greater).
  private func lowerBound(_ prefix: [UInt8], in range: Range<Int>, inclusiveOfPrefix: Bool) -> Int {
    var lo = range.lowerBound, hi = range.upperBound
    // the file's bytes are opened once for the whole search: a key typed runs thousands of these
    data.withUnsafeBytes { bytes in
      while lo < hi {
        let mid = (lo + hi) / 2
        let a = at(keyOffsets, mid, bytes), b = at(keyOffsets, mid + 1, bytes)
        let c = compare(UnsafeRawBufferPointer(rebasing: bytes[(keyBlob + a)..<(keyBlob + b)]), prefix)
        if c < 0 || (inclusiveOfPrefix && c == 0) { lo = mid + 1 } else { hi = mid }
      }
    }
    return lo
  }

  /// Compares a key's first `prefix.count` bytes with `prefix` (shorter keys that match sort before).
  @inline(__always) private func compare(_ key: UnsafeRawBufferPointer, _ prefix: [UInt8]) -> Int {
    let n = min(key.count, prefix.count)
    for j in 0..<n where key[j] != prefix[j] { return key[j] < prefix[j] ? -1 : 1 }
    return key.count < prefix.count ? -1 : 0
  }

  /// Whether `s` is letters a-z alone: already in lower case, folded and normalised.
  static func isPlain(_ s: String) -> Bool { !s.isEmpty && s.utf8.allSatisfy { (0x61...0x7A).contains($0) } }

  /// Whether `fold(s)` is longer than `prefix` and starts with it, without making the folded form of plain ASCII.
  static func foldExtends(_ s: String, _ prefix: [UInt8]) -> Bool {
    var n = 0
    for b in s.utf8 {
      guard b < 0x80 else {
        let folded = fold(s)
        return folded.count > prefix.count && folded.starts(with: prefix)
      }
      let c = b | 0x20
      guard (0x61...0x7A).contains(c) else { continue }
      if n == prefix.count { return true }
      if c != prefix[n] { return false }
      n += 1
    }
    return false
  }

  /// Letters Unicode does not decompose to a base letter, as a typist without their key spells them; the same as
  /// SPELLED_OUT in ios/tools/build_lexicons.py.
  static let spelledOut: [(String, String)] = [("ß", "ss"), ("æ", "ae"), ("œ", "oe"), ("ø", "o"), ("ł", "l"), ("đ", "d")]

  /// The typist's folded form of any text.
  public static func fold(_ s: String) -> [UInt8] {
    var t = s.lowercased()
    if t.utf8.contains(where: { $0 >= 0x80 }) {
      for (letter, spelled) in spelledOut where t.contains(letter) { t = t.replacingOccurrences(of: letter, with: spelled) }
    }
    return t.decomposedStringWithCanonicalMapping.unicodeScalars.compactMap { u in
      (0x61...0x7A).contains(u.value) ? UInt8(u.value) : nil
    }
  }
}

extension Lexicon {
  /// Builds a lexicon in memory, for the user's own words (learned words, the v2t dictionary). Same format
  /// and ordering as ios/tools/build_lexicons.py.
  public static func build(_ entries: [(word: String, frequency: Int)], language: String) throws -> Lexicon {
    var best: [String: (Int, [UInt8])] = [:]
    for (w, f) in entries {
      let k = fold(w)
      guard !k.isEmpty else { continue }
      if let old = best[w], old.0 >= f { continue }
      best[w] = (max(0, min(255, f)), k)
    }
    let rows = best.map { (key: $0.value.1, freq: $0.value.0, word: $0.key) }.sorted {
      $0.key != $1.key ? $0.key.lexicographicallyPrecedes($1.key) : ($0.freq != $1.freq ? $0.freq > $1.freq : Array($0.word.utf8).lexicographicallyPrecedes(Array($1.word.utf8)))
    }
    var keys = [UInt8](), words = [UInt8](), freqs = [UInt8]()
    var ko: [UInt32] = [0], wo: [UInt32] = [0]
    for r in rows {
      keys += r.key
      words += Array(r.word.utf8)
      ko.append(UInt32(keys.count))
      wo.append(UInt32(words.count))
      freqs.append(UInt8(r.freq))
    }
    var d = Data("V2TL".utf8)
    func put(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    for v in [1, UInt32(rows.count), UInt32(keys.count), UInt32(words.count)] { put(v) }
    ko.forEach(put)
    wo.forEach(put)
    d.append(contentsOf: freqs)
    d.append(contentsOf: keys)
    d.append(contentsOf: words)
    return try Lexicon(data: d, language: language)
  }
}
