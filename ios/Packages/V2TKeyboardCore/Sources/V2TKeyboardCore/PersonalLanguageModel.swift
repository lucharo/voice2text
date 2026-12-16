import Foundation

/// On-device personal word and word-pair counts learned from what the user types and keeps (#191).
///
/// The store holds only aggregate counts (unigrams, bigrams and an optional preferred casing for personal-only
/// words written with capitals mid-sentence), never sentences, message order or timestamps. Words typed in
/// password, one-time-code or payment fields are never recorded.
///
/// Counts stay strictly bounded (`maxUnigrams`, `maxBigrams`, `maxFollowersPerPrev`) so memory and disk stay a
/// small fraction of the iOS keyboard extension's ~60-70 MB limit: overflowing a table halves all counts (natural
/// aging toward current vocabulary) and drops zeroed entries.
public final class PersonalLanguageModel: @unchecked Sendable {
  /// Sentinel `previous` key for words typed at the start of a sentence or field.
  public static let sentenceStartKey = "^"
  /// How many times an out-of-lexicon word must be typed and kept before autocorrect leaves it alone and the bar
  /// can suggest it as a known word.
  public static let defaultKnownThreshold = 3
  /// Maximum distinct unigrams kept in memory and on disk (~0.6 MB RAM at cap).
  public static let defaultMaxUnigrams = 10_000
  /// Maximum distinct `(prev, next)` pairs kept across all contexts (~2 MB RAM at cap).
  public static let defaultMaxBigrams = 25_000
  /// Maximum followers kept per previous word so per-key prediction stays O(1).
  public static let defaultMaxFollowersPerPrev = 32
  /// Words longer than this are ignored (URLs, tokens, pasted noise).
  public static let maxWordLength = 40
  /// File names inside the store directory.
  public static let countsFileName = "counts.json"
  public static let resetFileName = "reset"

  public struct Stats: Equatable, Sendable {
    public let uniqueWords: Int
    public let uniquePairs: Int
    public let totalWords: UInt64
    public let knownWords: Int
    public var isEmpty: Bool { uniqueWords == 0 && uniquePairs == 0 }

    public init(uniqueWords: Int = 0, uniquePairs: Int = 0, totalWords: UInt64 = 0, knownWords: Int = 0) {
      self.uniqueWords = uniqueWords
      self.uniquePairs = uniquePairs
      self.totalWords = totalWords
      self.knownWords = knownWords
    }
  }

  public struct Snapshot: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var totalWords: UInt64 = 0
    public var unigrams: [String: UInt32] = [:]
    public var bigrams: [String: [String: UInt32]] = [:]
    /// Preferred spelling for words typed with capitals mid-sentence (e.g. "Fluide", "Priya").
    public var display: [String: String] = [:]

    public init(version: Int = 1, totalWords: UInt64 = 0, unigrams: [String: UInt32] = [:],
                bigrams: [String: [String: UInt32]] = [:], display: [String: String] = [:]) {
      self.version = version
      self.totalWords = totalWords
      self.unigrams = unigrams
      self.bigrams = bigrams
      self.display = display
    }
  }

  public let knownThreshold: Int
  public let maxUnigrams: Int
  public let maxBigrams: Int
  public let maxFollowersPerPrev: Int

  private let lock = NSLock()
  private var unigrams: [String: UInt32] = [:]
  private var totalWordsCount: UInt64 = 0
  private var bigrams: [String: [String: UInt32]] = [:]
  private var prevTotals: [String: UInt32] = [:]
  private var totalBigramEntries = 0
  /// Preferred mid-sentence display spelling keyed by normalized word.
  /// - absent (`nil`): seen only at sentence start so far (no mid-sentence casing evidence yet)
  /// - equals `key`: confirmed lowercase mid-sentence (prevents a one-off capitalised use from overriding it)
  /// - differs from `key`: confirmed capitalised mid-sentence name/term (e.g. "Zorblax", "iPhone")
  private var displayForms: [String: String] = [:]

  /// Unflushed increments since the last load/save, so concurrent writers merge cleanly and a reset from the app
  /// drops pending in-memory counts instead of resurrecting pre-reset data.
  private var deltaUnigrams: [String: UInt32] = [:]
  private var deltaBigrams: [String: [String: UInt32]] = [:]
  private var deltaDisplay: [String: String?] = [:]
  private var loadedResetStamp: Double = 0
  private var dirtyCount = 0

  /// Bumps on any record, load or reset (invalidates `Suggester`'s ranking memo).
  private var _version: UInt64 = 0
  /// Bumps when the set of words at or above `knownThreshold` changes (invalidates `Suggester`'s beam memo and
  /// cached personal lexicon).
  private var _knownVersion: UInt64 = 0
  private var cachedLexiconVersion: UInt64 = .max
  private var cachedBuiltInIDs: [ObjectIdentifier] = []
  private var cachedLexicon: Lexicon?

  public init(knownThreshold: Int = PersonalLanguageModel.defaultKnownThreshold,
              maxUnigrams: Int = PersonalLanguageModel.defaultMaxUnigrams,
              maxBigrams: Int = PersonalLanguageModel.defaultMaxBigrams,
              maxFollowersPerPrev: Int = PersonalLanguageModel.defaultMaxFollowersPerPrev) {
    self.knownThreshold = max(1, knownThreshold)
    self.maxUnigrams = max(16, maxUnigrams)
    self.maxBigrams = max(16, maxBigrams)
    self.maxFollowersPerPrev = max(4, maxFollowersPerPrev)
  }

  public var version: UInt64 {
    lock.lock(); defer { lock.unlock() }
    return _version
  }

  public var knownVersion: UInt64 {
    lock.lock(); defer { lock.unlock() }
    return _knownVersion
  }

  public var totalWords: UInt64 {
    lock.lock(); defer { lock.unlock() }
    return totalWordsCount
  }

  public var stats: Stats {
    lock.lock(); defer { lock.unlock() }
    let known = unigrams.values.reduce(0) { $0 + (Int($1) >= knownThreshold ? 1 : 0) }
    return Stats(uniqueWords: unigrams.count, uniquePairs: totalBigramEntries, totalWords: totalWordsCount, knownWords: known)
  }

  public var pendingWrites: Int {
    lock.lock(); defer { lock.unlock() }
    return dirtyCount
  }

  /// Normalises a word for counting: lowercase with straight apostrophes. Returns nil for anything that should
  /// not enter the count store (digits, punctuation, empty, overly long tokens).
  public static func normalize(_ word: String) -> String? {
    // a plain lowercase word is its own normal form: every word a key could mean is looked up here, hundreds a key
    if word.utf8.count <= maxWordLength, Lexicon.isPlain(word) { return word }
    let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= maxWordLength else { return nil }
    var out = ""
    out.reserveCapacity(trimmed.count)
    var hasLetter = false
    for ch in trimmed {
      if ch.isLetter {
        hasLetter = true
        out.append(contentsOf: ch.lowercased())
      } else if ch == "'" || ch == "’" {
        // reject leading or trailing bare apostrophes
        if out.isEmpty { return nil }
        out.append("'")
      } else {
        return nil
      }
    }
    guard hasLetter, out.last != "'", !Lexicon.fold(out).isEmpty else { return nil }
    return out
  }

  /// Records a word the user typed and kept, optionally following `previous` (or the start of a sentence when
  /// `sentenceStart` is true and `previous` is nil).
  ///
  /// Single-letter words are recorded only when `allowSingleLetter` is true (e.g. valid built-in words like "I",
  /// "a", "y", "o") so stray single-key slips never enter the store.
  @discardableResult
  public func record(word: String, previous: String? = nil, sentenceStart: Bool = false, allowSingleLetter: Bool = true) -> Bool {
    guard let key = Self.normalize(word) else { return false }
    if key.count == 1, !allowSingleLetter { return false }
    let prevKey: String?
    if let p = previous {
      prevKey = Self.normalize(p)
    } else if sentenceStart {
      prevKey = Self.sentenceStartKey
    } else {
      prevKey = nil
    }
    // Track preferred display casing when a word is written with capitals mid-sentence (not ALL CAPS shouts).
    let hasUpper = word.contains(where: \.isUppercase)
    let allUpper = word.count >= 2 && word == word.uppercased() && word != word.lowercased()
    let straightened = word.replacingOccurrences(of: "’", with: "'")

    lock.lock()
    defer { lock.unlock() }
    let oldCount = unigrams[key] ?? 0
    let newCount = oldCount &+ 1
    unigrams[key] = newCount
    totalWordsCount &+= 1
    deltaUnigrams[key, default: 0] &+= 1

    var displayChanged = false
    if !sentenceStart {
      if hasUpper && !allUpper {
        // Set capitalised display form unless lowercase mid-sentence usage was already observed.
        if displayForms[key] != key, displayForms[key] != straightened {
          displayForms[key] = straightened
          deltaDisplay[key] = .some(straightened)
          displayChanged = true
        }
      } else if !hasUpper {
        // Record explicit lowercase mid-sentence evidence so it survives flushes and reloads.
        if displayForms[key] != key {
          displayForms[key] = key
          deltaDisplay[key] = .some(key)
          displayChanged = true
        }
      }
    }

    if let p = prevKey {
      var followers = bigrams[p] ?? [:]
      let existed = followers[key] != nil
      followers[key, default: 0] &+= 1
      prevTotals[p, default: 0] &+= 1
      if !existed { totalBigramEntries += 1 }
      if followers.count > maxFollowersPerPrev {
        pruneContextLocked(&followers, prev: p)
      }
      bigrams[p] = followers
      var dFollowers = deltaBigrams[p] ?? [:]
      dFollowers[key, default: 0] &+= 1
      deltaBigrams[p] = dFollowers
    }

    let crossedKnown = Int(oldCount) < knownThreshold && Int(newCount) >= knownThreshold
    var prunedKnown = false
    if unigrams.count > maxUnigrams {
      prunedKnown = pruneUnigramsLocked() || prunedKnown
    }
    if totalBigramEntries > maxBigrams {
      pruneBigramsLocked()
    }
    _version &+= 1
    dirtyCount += 1
    if crossedKnown || prunedKnown || (displayChanged && Int(newCount) >= knownThreshold) {
      _knownVersion &+= 1
    }
    return true
  }

  /// Number of times `word` has been typed and kept.
  public func unigramCount(_ word: String) -> UInt32 {
    guard let key = Self.normalize(word) else { return 0 }
    lock.lock(); defer { lock.unlock() }
    return unigrams[key] ?? 0
  }

  /// True once `word` has been typed and kept at least `knownThreshold` times (and is at least 2 letters).
  public func isKnown(_ word: String) -> Bool {
    guard let key = Self.normalize(word), key.count >= 2 else { return false }
    lock.lock(); defer { lock.unlock() }
    return Int(unigrams[key] ?? 0) >= knownThreshold
  }

  /// Preferred display spelling for `key` (returns `key` itself when lowercase).
  public func displayWord(for key: String) -> String {
    let norm = Self.normalize(key) ?? key.lowercased()
    lock.lock(); defer { lock.unlock() }
    return displayForms[norm] ?? norm
  }

  /// Count of `(previous, next)` pair (`previous == nil` reads sentence-start counts when `sentenceStart` is true).
  public func bigramCount(previous: String?, sentenceStart: Bool = false, next: String) -> UInt32 {
    guard let nextKey = Self.normalize(next) else { return 0 }
    let prevKey: String
    if let p = previous {
      guard let norm = Self.normalize(p) else { return 0 }
      prevKey = norm
    } else if sentenceStart {
      prevKey = Self.sentenceStartKey
    } else {
      return 0
    }
    lock.lock(); defer { lock.unlock() }
    return bigrams[prevKey]?[nextKey] ?? 0
  }

  /// Follower counts for `previous` (or sentence start when `previous == nil && sentenceStart`), with total count
  /// across followers of that context.
  public func followers(of previous: String?, sentenceStart: Bool = false) -> (counts: [String: UInt32], total: UInt32, display: [String: String]) {
    let prevKey: String
    if let p = previous {
      guard let norm = Self.normalize(p) else { return ([:], 0, [:]) }
      prevKey = norm
    } else if sentenceStart {
      prevKey = Self.sentenceStartKey
    } else {
      return ([:], 0, [:])
    }
    lock.lock(); defer { lock.unlock() }
    guard let map = bigrams[prevKey], !map.isEmpty else { return ([:], 0, [:]) }
    let tot = prevTotals[prevKey] ?? map.values.reduce(0, +)
    var disp: [String: String] = [:]
    for k in map.keys { if let d = displayForms[k] { disp[k] = d } }
    return (map, tot, disp)
  }

  /// Top `limit` words by personal unigram count (each at least 2 letters), commonest first.
  public func topWords(limit: Int = 5) -> [(word: String, count: UInt32)] {
    lock.lock(); defer { lock.unlock() }
    return unigrams
      .filter { $0.key.count >= 2 && Int($0.value) >= knownThreshold }
      .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
      .prefix(limit)
      .map { (displayForms[$0.key] ?? $0.key, $0.value) }
  }

  /// Top `limit` words in the store whose folded form strictly extends `prefix`, ranked by personal unigram count.
  /// Allows personally frequent built-in words outside a prefix's static top-3 shortlist to enter completions.
  func topWords(matchingFoldedPrefix prefix: [UInt8], limit: Int) -> [(key: String, display: String, count: UInt32)] {
    guard !prefix.isEmpty, limit > 0 else { return [] }
    lock.lock()
    defer { lock.unlock() }
    var best: [(key: String, count: UInt32)] = []
    best.reserveCapacity(limit + 1)
    for (k, c) in unigrams where c > 0 {
      if best.count >= limit {
        let last = best[best.count - 1]
        if c < last.count || (c == last.count && k >= last.key) { continue }
      }
      guard Lexicon.foldExtends(k, prefix) else { continue }
      best.append((k, c))
      best.sort { $0.count != $1.count ? $0.count > $1.count : $0.key < $1.key }
      if best.count > limit { best.removeLast() }
    }
    return best.map { ($0.key, displayForms[$0.key] ?? $0.key, $0.count) }
  }

  /// Picks up to `limit` entries from `lex` within `range` with the highest live unigram counts, under a single lock.
  func topLexiconEntries(in lex: Lexicon, range: Range<Int>, limit: Int) -> [(Int, Int)] {
    guard !range.isEmpty, limit > 0 else { return [] }
    lock.lock()
    defer { lock.unlock() }
    var best: [(entry: Int, count: UInt32)] = []
    best.reserveCapacity(limit + 1)
    for j in range {
      let key = lex.word(j).lowercased().replacingOccurrences(of: "’", with: "'")
      guard let c = unigrams[key], c > 0, best.count < limit || c > best[best.count - 1].count else { continue }
      best.append((j, c))
      best.sort { $0.count != $1.count ? $0.count > $1.count : $0.entry < $1.entry }
      if best.count > limit { best.removeLast() }
    }
    return best.map { ($0.entry, 128) }
  }

  /// Cached in-memory `Lexicon` of personal words that reached `knownThreshold` and are NOT already in
  /// `builtIn`, together with the exact `_knownVersion` sampled under the same lock so `Suggester` never
  /// pairs an immutable lexicon list with a mismatched version or beam cache.
  public func knownLexiconSnapshot(excluding builtIn: [Lexicon]) -> (lexicon: Lexicon?, version: UInt64) {
    let ids = builtIn.map { ObjectIdentifier($0) }
    lock.lock()
    let ver = _knownVersion
    if cachedLexiconVersion == ver && cachedBuiltInIDs == ids {
      let lex = cachedLexicon
      lock.unlock()
      return (lex, ver)
    }
    let candidates: [(String, UInt32)] = unigrams.compactMap { k, c in
      guard k.count >= 2, Int(c) >= knownThreshold else { return nil }
      return (displayForms[k] ?? k, c)
    }
    lock.unlock()

    let builtInContains: (String) -> Bool = { word in
      let lower = word.lowercased()
      let folded = Lexicon.fold(word)
      return builtIn.contains { lex in
        lex.exactRange(folded).contains { lex.word($0).lowercased() == lower && lex.frequency($0) > 0 }
      }
    }
    var entries: [(word: String, frequency: Int)] = []
    for (w, _) in candidates where !builtInContains(w) {
      // Mid-range placeholder frequency; `Suggester` scores personal-only words from live personal counts.
      entries.append((w, 128))
    }
    let built: Lexicon? = entries.isEmpty ? nil : (try? Lexicon.build(entries, language: "_personal"))
    lock.lock()
    if _knownVersion == ver {
      cachedLexiconVersion = ver
      cachedBuiltInIDs = ids
      cachedLexicon = built
    }
    lock.unlock()
    return (built, ver)
  }

  /// Convenience wrapper returning only the `Lexicon?` from `knownLexiconSnapshot(excluding:)`.
  public func knownLexicon(excluding builtIn: [Lexicon]) -> Lexicon? {
    knownLexiconSnapshot(excluding: builtIn).lexicon
  }

  /// Clears all in-memory counts.
  public func resetInMemory() {
    lock.lock(); defer { lock.unlock() }
    clearLocked()
  }

  /// Returns an immutable copy of all counts.
  public func snapshot() -> Snapshot {
    lock.lock(); defer { lock.unlock() }
    return Snapshot(version: 1, totalWords: totalWordsCount, unigrams: unigrams, bigrams: bigrams, display: displayForms)
  }

  /// Replaces in-memory counts with `snap` (for tests or reload).
  public func replace(with snap: Snapshot, resetStamp: Double = 0) {
    lock.lock(); defer { lock.unlock() }
    applySnapshotLocked(snap, resetStamp: resetStamp)
  }

  // MARK: persistence (App Group folder, NSFileCoordinator-safe)

  /// Loads counts from `directory`, resetting in-memory state if the file is absent or unreadable.
  public func load(from directory: URL) {
    if FileManager.default.fileExists(atPath: directory.path) {
      Self.excludeFromBackups(directory)
    }
    var snap = Snapshot()
    var stamp: Double = 0
    KeyboardDebugLog.coordinate(directory, writing: false) {
      stamp = Self.readResetStamp(in: directory)
      let file = directory.appending(path: Self.countsFileName)
      if let data = try? Data(contentsOf: file),
         let decoded = try? JSONDecoder().decode(Snapshot.self, from: data),
         decoded.version == 1 {
        snap = decoded
      }
    }
    lock.lock()
    applySnapshotLocked(snap, resetStamp: stamp)
    lock.unlock()
  }

  /// Flushes any pending counts to `directory`. If the app ran `clear(in:)` since this instance loaded, pending
  /// pre-reset counts are discarded and nothing is written over the reset store.
  @discardableResult
  public func flush(to directory: URL) -> Bool {
    lock.lock()
    guard dirtyCount > 0 else { lock.unlock(); return false }
    let dUni = deltaUnigrams
    let dBi = deltaBigrams
    let dDisp = deltaDisplay
    let dCount = dirtyCount
    let baseReset = loadedResetStamp
    deltaUnigrams = [:]
    deltaBigrams = [:]
    deltaDisplay = [:]
    dirtyCount = 0
    lock.unlock()

    var wrote = false
    var resetObserved: Double?
    var mergedSnapshot: Snapshot?
    try? Self.prepareDirectory(directory)
    KeyboardDebugLog.coordinate(directory, writing: true) {
      let diskReset = Self.readResetStamp(in: directory)
      if diskReset > baseReset {
        // The user tapped Reset in the app while this keyboard held older counts: drop them.
        resetObserved = diskReset
        return
      }
      let file = directory.appending(path: Self.countsFileName)
      var disk = Snapshot()
      if let data = try? Data(contentsOf: file),
         let decoded = try? JSONDecoder().decode(Snapshot.self, from: data),
         decoded.version == 1 {
        disk = decoded
      }
      // Merge deltas into disk snapshot
      for (k, c) in dUni {
        disk.unigrams[k, default: 0] &+= c
        disk.totalWords &+= UInt64(c)
      }
      for (p, map) in dBi {
        var followers = disk.bigrams[p] ?? [:]
        for (k, c) in map { followers[k, default: 0] &+= c }
        disk.bigrams[p] = followers
      }
      for (k, v) in dDisp {
        if let s = v { disk.display[k] = s } else { disk.display.removeValue(forKey: k) }
      }
      Self.enforceCaps(on: &disk, maxUnigrams: maxUnigrams, maxBigrams: maxBigrams, maxFollowersPerPrev: maxFollowersPerPrev)
      if let data = try? JSONEncoder().encode(disk) {
        do {
          try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
          wrote = true
          mergedSnapshot = disk
        } catch {
          wrote = false
        }
      }
    }

    if let r = resetObserved {
      // The app reset the store after `baseReset`: discard every delta from that pre-reset generation so
      // counts recorded before the user tapped Reset can never be resurrected on a later flush.
      lock.lock()
      applySnapshotLocked(Snapshot(), resetStamp: r)
      lock.unlock()
      return false
    }
    if let merged = mergedSnapshot {
      lock.lock()
      // Re-apply any concurrent deltas added while writing on top of merged disk state.
      let postUni = deltaUnigrams, postBi = deltaBigrams, postDisp = deltaDisplay, postDirty = dirtyCount
      applySnapshotLocked(merged, resetStamp: baseReset)
      for (k, c) in postUni { unigrams[k, default: 0] &+= c; totalWordsCount &+= UInt64(c); deltaUnigrams[k, default: 0] &+= c }
      for (p, map) in postBi {
        var f = bigrams[p] ?? [:]
        for (k, c) in map {
          if f[k] == nil { totalBigramEntries += 1 }
          f[k, default: 0] &+= c
          prevTotals[p, default: 0] &+= c
        }
        bigrams[p] = f
        deltaBigrams[p] = map
      }
      for (k, v) in postDisp {
        if let s = v { displayForms[k] = s } else { displayForms.removeValue(forKey: k) }
        deltaDisplay[k] = v
      }
      dirtyCount = postDirty
      lock.unlock()
    } else if !wrote {
      // Write failed (e.g. locked container or full disk): keep the deltas so a later flush retries.
      lock.lock()
      for (k, c) in dUni { deltaUnigrams[k, default: 0] &+= c }
      for (p, map) in dBi {
        var f = deltaBigrams[p] ?? [:]
        for (k, c) in map { f[k, default: 0] &+= c }
        deltaBigrams[p] = f
      }
      for (k, v) in dDisp where deltaDisplay[k] == nil { deltaDisplay[k] = v }
      dirtyCount += dCount
      lock.unlock()
    }
    return wrote
  }

  /// Synchronises memory with `directory` without clobbering unpersisted deltas after an I/O failure:
  /// - When there are no pending writes, reloads the latest disk snapshot (picking up resets or other writers).
  /// - When there are pending writes, flushes (which merges with disk on success, wipes cleanly on reset, or
  ///   preserves the restored deltas in memory for retry if the write fails).
  public func sync(with directory: URL) {
    if pendingWrites == 0 {
      load(from: directory)
    } else {
      _ = flush(to: directory)
    }
  }

  /// Deletes the persisted count file and records a reset timestamp so any open keyboard drops pre-reset counts.
  /// Returns true only if the reset marker was written before removing `counts.json` (and removal succeeded).
  @discardableResult
  public static func clear(in directory: URL, now: Date = Date()) -> Bool {
    do {
      try prepareDirectory(directory)
    } catch {
      return false
    }
    var cleared = false
    KeyboardDebugLog.coordinate(directory, writing: true) {
      let stamp = max(now.timeIntervalSince1970, readResetStamp(in: directory) + 0.001)
      let resetURL = directory.appending(path: resetFileName)
      let countsURL = directory.appending(path: countsFileName)
      do {
        try String(stamp).write(to: resetURL, atomically: true, encoding: .utf8)
        if FileManager.default.fileExists(atPath: countsURL.path) {
          try FileManager.default.removeItem(at: countsURL)
        }
        cleared = true
      } catch {
        cleared = false
      }
    }
    return cleared
  }

  /// Reads the stats of the persisted store without keeping it in memory (for the app's Settings screen).
  public static func stats(in directory: URL) -> Stats {
    let m = PersonalLanguageModel()
    m.load(from: directory)
    return m.stats
  }

  /// Bytes used on disk by the counts file.
  public static func bytes(in directory: URL) -> Int {
    let file = directory.appending(path: countsFileName)
    return (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
  }

  // MARK: internals

  /// Creates `directory` if needed and marks it excluded from iCloud/device backups so learned typing counts
  /// stay strictly on this device.
  private static func prepareDirectory(_ directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    excludeFromBackups(directory)
  }

  private static func excludeFromBackups(_ directory: URL) {
    var url = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? url.setResourceValues(values)
  }

  private static func readResetStamp(in directory: URL) -> Double {
    (try? String(contentsOf: directory.appending(path: resetFileName), encoding: .utf8)).flatMap(Double.init) ?? 0
  }

  private func clearLocked() {
    unigrams = [:]
    totalWordsCount = 0
    bigrams = [:]
    prevTotals = [:]
    totalBigramEntries = 0
    displayForms = [:]
    deltaUnigrams = [:]
    deltaBigrams = [:]
    deltaDisplay = [:]
    dirtyCount = 0
    cachedLexicon = nil
    cachedLexiconVersion = .max
    cachedBuiltInIDs = []
    _version &+= 1
    _knownVersion &+= 1
  }

  private func applySnapshotLocked(_ snap: Snapshot, resetStamp: Double) {
    unigrams = snap.unigrams
    totalWordsCount = snap.unigrams.values.reduce(0) { $0 + UInt64($1) }
    bigrams = snap.bigrams
    prevTotals = snap.bigrams.mapValues { $0.values.reduce(0, +) }
    totalBigramEntries = snap.bigrams.values.reduce(0) { $0 + $1.count }
    displayForms = snap.display
    deltaUnigrams = [:]
    deltaBigrams = [:]
    deltaDisplay = [:]
    dirtyCount = 0
    loadedResetStamp = resetStamp
    cachedLexicon = nil
    cachedLexiconVersion = .max
    cachedBuiltInIDs = []
    _version &+= 1
    _knownVersion &+= 1
  }

  private func pruneContextLocked(_ followers: inout [String: UInt32], prev: String) {
    let target = max(1, (maxFollowersPerPrev * 3) / 4)
    let kept = followers.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(target)
    totalBigramEntries -= followers.count - kept.count
    followers = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    prevTotals[prev] = followers.values.reduce(0, +)
  }

  /// Halves unigram counts on overflow, dropping zeros; if still above cap, keeps the top 80%. Returns true if
  /// any word dropped below `knownThreshold`.
  private func pruneUnigramsLocked() -> Bool {
    var knownChanged = false
    var next: [String: UInt32] = [:]
    next.reserveCapacity(unigrams.count)
    var total: UInt64 = 0
    for (k, c) in unigrams {
      let decayed = c >> 1
      if decayed > 0 {
        next[k] = decayed
        total &+= UInt64(decayed)
        if Int(c) >= knownThreshold && Int(decayed) < knownThreshold { knownChanged = true }
      } else {
        if Int(c) >= knownThreshold { knownChanged = true }
        displayForms.removeValue(forKey: k)
      }
    }
    if next.count > maxUnigrams {
      let target = max(1, (maxUnigrams * 4) / 5)
      let kept = next.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(target)
      let keptKeys = Set(kept.map(\.key))
      for (k, c) in next where !keptKeys.contains(k) {
        if Int(c) >= knownThreshold { knownChanged = true }
        displayForms.removeValue(forKey: k)
      }
      next = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
      total = next.values.reduce(0) { $0 + UInt64($1) }
    }
    unigrams = next
    totalWordsCount = total
    return knownChanged
  }

  /// Halves bigram counts on overflow, dropping zeros; if still above cap, keeps the top 80% pairs.
  private func pruneBigramsLocked() {
    var next: [String: [String: UInt32]] = [:]
    var nextTotals: [String: UInt32] = [:]
    var count = 0
    for (p, map) in bigrams {
      var reduced: [String: UInt32] = [:]
      var tot: UInt32 = 0
      for (k, c) in map {
        let d = c >> 1
        if d > 0 { reduced[k] = d; tot &+= d }
      }
      if !reduced.isEmpty {
        next[p] = reduced
        nextTotals[p] = tot
        count += reduced.count
      }
    }
    if count > maxBigrams {
      let target = max(1, (maxBigrams * 4) / 5)
      var flat: [(String, String, UInt32)] = []
      flat.reserveCapacity(count)
      for (p, map) in next { for (k, c) in map { flat.append((p, k, c)) } }
      flat.sort { $0.2 != $1.2 ? $0.2 > $1.2 : ($0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1) }
      next = [:]
      nextTotals = [:]
      count = 0
      for (p, k, c) in flat.prefix(target) {
        next[p, default: [:]][k] = c
        nextTotals[p, default: 0] &+= c
        count += 1
      }
    }
    bigrams = next
    prevTotals = nextTotals
    totalBigramEntries = count
  }

  private static func enforceCaps(on snap: inout Snapshot, maxUnigrams: Int, maxBigrams: Int, maxFollowersPerPrev: Int) {
    let temp = PersonalLanguageModel(maxUnigrams: maxUnigrams, maxBigrams: maxBigrams, maxFollowersPerPrev: maxFollowersPerPrev)
    temp.applySnapshotLocked(snap, resetStamp: 0)
    for p in Array(temp.bigrams.keys) {
      if var f = temp.bigrams[p], f.count > maxFollowersPerPrev {
        temp.pruneContextLocked(&f, prev: p)
        temp.bigrams[p] = f
      }
    }
    if temp.unigrams.count > maxUnigrams { _ = temp.pruneUnigramsLocked() }
    if temp.totalBigramEntries > maxBigrams { temp.pruneBigramsLocked() }
    snap = temp.snapshot()
  }
}
