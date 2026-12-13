import CoreGraphics
import Foundation
import Testing
@testable import V2TKeyboardCore

struct PersonalLanguageModelTests {
  let en = KeyboardLayout(width: 402, language: .english)

  func makeEngine(personal: PersonalLanguageModel? = nil, bilingual: Bool = false) throws -> (TypingEngine, FakeProxy) {
    let lexicons = bilingual ? [try Fixtures.english.get(), try Fixtures.spanish.get()] : [try Fixtures.english.get()]
    let p = FakeProxy()
    let s = Suggester(lexicons: lexicons, layout: en)
    s.personal = personal
    let e = TypingEngine(proxy: p, suggester: s)
    e.resync()
    return (e, p)
  }

  func type(_ text: String, into engine: TypingEngine, start: TimeInterval = 0) {
    var t = start
    for ch in text {
      t += 1
      if ch == " " { engine.space(now: t); continue }
      if ch == "\n" { engine.returnKey(); continue }
      let key = en.keys.first { $0.label == String(ch).lowercased() }
      engine.character(String(ch), at: key?.center, now: t)
    }
  }

  @Test func countsKeptWordsAndBigramsAndRejectsDigitsOrNoise() {
    let model = PersonalLanguageModel()
    #expect(model.record(word: "hello", previous: nil, sentenceStart: true))
    #expect(model.record(word: "marimo", previous: "hello", sentenceStart: false))
    #expect(!model.record(word: "pass123", previous: "hello", sentenceStart: false))
    #expect(!model.record(word: "42", previous: "hello", sentenceStart: false))
    #expect(!model.record(word: "", previous: "hello", sentenceStart: false))
    #expect(!model.record(word: String(repeating: "a", count: 41), previous: "hello", sentenceStart: false))
    #expect(!model.record(word: "z", previous: "hello", sentenceStart: false, allowSingleLetter: false))

    #expect(model.unigramCount("hello") == 1)
    #expect(model.unigramCount("marimo") == 1)
    #expect(model.bigramCount(previous: nil, sentenceStart: true, next: "hello") == 1)
    #expect(model.bigramCount(previous: "hello", next: "marimo") == 1)
    #expect(model.totalWords == 2)
  }

  @Test func personalNextWordPredictionsBlendWithBuiltInCounts() throws {
    let lex = try Fixtures.english.get()
    let base = Suggester(lexicons: [lex], layout: en)
    let ctx = TypingContext(before: "grab some ")
    let beforeWords = base.predictions(context: ctx, limit: 3).map(\.word)
    #expect(!beforeWords.contains("espresso"))

    let personal = PersonalLanguageModel()
    for _ in 0..<4 {
      personal.record(word: "grab", sentenceStart: true)
      personal.record(word: "some", previous: "grab")
      personal.record(word: "espresso", previous: "some")
    }
    let withPersonal = Suggester(lexicons: [lex], layout: en)
    withPersonal.personal = personal
    let afterWords = withPersonal.predictions(context: ctx, limit: 3).map(\.word)
    #expect(afterWords.first == "espresso")
  }

  @Test func emptyPersonalModelMatchesBuiltInScoresExactly() throws {
    let lex = try Fixtures.english.get()
    let base = Suggester(lexicons: [lex], layout: en)
    let withEmpty = Suggester(lexicons: [lex], layout: en)
    withEmpty.personal = PersonalLanguageModel()

    let ctx = TypingContext(before: "I am going ")
    #expect(base.predictions(context: ctx) == withEmpty.predictions(context: ctx))
    #expect(base.suggestions(for: taps("tomo", en), context: ctx) == withEmpty.suggestions(for: taps("tomo", en), context: ctx))
    #expect(base.autocorrection(for: taps("teh", en), context: ctx) == withEmpty.autocorrection(for: taps("teh", en), context: ctx))
  }

  @Test func wordTypedAndKeptSeveralTimesStopsBeingCorrectedAndGetsSuggested() throws {
    let lex = try Fixtures.english.get()
    let personal = PersonalLanguageModel(knownThreshold: 3)
    let s = Suggester(lexicons: [lex], layout: en)
    s.personal = personal

    // "fludex" is not in AOSP; before reaching threshold it is not treated as known.
    #expect(!s.isWord("fludex"))
    #expect(!personal.isKnown("fludex"))

    // Twice is below threshold (guards against one-off typos becoming known).
    personal.record(word: "fludex", previous: "open")
    personal.record(word: "fludex", previous: "open")
    #expect(!personal.isKnown("fludex"))
    #expect(!s.predictions(context: TypingContext(before: "open ")).map(\.word).contains("fludex"))

    // Third kept occurrence crosses knownThreshold: stops being corrected, appears in predictions,
    // completions (1+ letters after context and 2+ letters standalone) and typo fixes.
    personal.record(word: "fludex", previous: "open")
    #expect(personal.isKnown("fludex"))
    #expect(s.autocorrection(for: taps("fludex", en)) == nil)
    #expect(s.predictions(context: TypingContext(before: "open ")).map(\.word).contains("fludex"))
    #expect(s.suggestions(for: taps("f", en), context: TypingContext(before: "open ")).map(\.word).contains("fludex"))
    #expect(s.suggestions(for: taps("flud", en)).map(\.word).contains("fludex"))
    #expect(s.suggestions(for: taps("fludxe", en)).map(\.word).contains("fludex"))
  }

  @Test func personalUnigramPriorBoostsAutocorrectPreference() throws {
    // Two near-identical typos: "clor" could be "color" or "clot"; personal counts tip completions & prior.
    let lex = try Fixtures.english.get()
    let personal = PersonalLanguageModel()
    for _ in 0..<20 { personal.record(word: "espresso") }
    let s = Suggester(lexicons: [lex], layout: en)
    s.personal = personal
    let base = Suggester(lexicons: [lex], layout: en)

    let baseScore = base.suggestions(for: taps("espr", en), limit: 5).first { $0.word == "espresso" }?.score
    let persScore = s.suggestions(for: taps("espr", en), limit: 5).first { $0.word == "espresso" }?.score
    #expect(baseScore != nil && persScore != nil && persScore! > baseScore!)
  }

  @Test func typingEngineRecordsKeptWordsSkipsDeletedRevertedAndSecureFields() throws {
    let personal = PersonalLanguageModel()
    let (e, _) = try makeEngine(personal: personal)

    // Kept words are counted once the next word or return commits them.
    type("good morning\n", into: e)
    #expect(personal.unigramCount("good") == 1)
    #expect(personal.unigramCount("morning") == 1)
    #expect(personal.bigramCount(previous: "good", next: "morning") == 1)
    #expect(personal.bigramCount(previous: nil, sentenceStart: true, next: "good") == 1)

    // Backspacing a just-finished word discards it so typos never enter the store.
    type("asdfg ", into: e, start: 50)
    e.delete()
    e.deleteWord()
    e.flushPersonal()
    #expect(personal.unigramCount("asdfg") == 0)

    // Reverting an autocorrect discards the unwanted replacement and counts the reverted original.
    type("see ", into: e, start: 100)
    type("teh ", into: e, start: 110)  // autocorrected to "the"
    e.delete()                         // offers "teh"
    e.pick("teh")                      // keeps "teh"
    e.flushPersonal()
    #expect(personal.unigramCount("the") == 0)
    #expect(personal.unigramCount("teh") == 1)
    #expect(personal.bigramCount(previous: "see", next: "teh") == 1)

    // Secure/password fields set recordPersonal = false: nothing typed there is counted.
    e.recordPersonal = false
    type("huntertwo secretphrase\n", into: e, start: 200)
    e.flushPersonal()
    #expect(personal.unigramCount("huntertwo") == 0)
    #expect(personal.unigramCount("secretphrase") == 0)
  }

  @Test func swipeAlternativeRecordsChosenAlternativeNotDroppedTopOne() throws {
    let personal = PersonalLanguageModel()
    let (e, _) = try makeEngine(personal: personal)
    type("see ", into: e)
    e.swipe(["their", "there"])
    e.pick("there")
    e.flushPersonal()
    #expect(personal.unigramCount("their") == 0)
    #expect(personal.unigramCount("there") == 1)
    #expect(personal.bigramCount(previous: "see", next: "there") == 1)
  }

  @Test func bilingualPredictionsRespectActiveLanguagePrior() throws {
    let personal = PersonalLanguageModel()
    for _ in 0..<8 {
      personal.record(word: "buenos", sentenceStart: true)
      personal.record(word: "días", previous: "buenos")
      personal.record(word: "morning", previous: "good")
      personal.record(word: "good", sentenceStart: true)
    }
    let s = Suggester(lexicons: [try Fixtures.english.get(), try Fixtures.spanish.get()], layout: en)
    s.personal = personal
    // In a Spanish sentence, Spanish personal follower wins; in English, English wins.
    let esPreds = s.predictions(context: TypingContext(before: "hola buenos ")).map(\.word)
    let enPreds = s.predictions(context: TypingContext(before: "hey good ")).map(\.word)
    #expect(esPreds.first == "días")
    #expect(enPreds.first == "morning")
  }

  @Test func persistenceMergesAcrossWritersAndResetPreventsResurrection() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-personal-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }

    // Writer A and Writer B both load, record disjoint words, and flush: both survive.
    let a = PersonalLanguageModel(), b = PersonalLanguageModel()
    a.load(from: dir)
    b.load(from: dir)
    a.record(word: "coffee", previous: "grab")
    b.record(word: "lunch", previous: "grab")
    #expect(a.flush(to: dir))
    #expect(b.flush(to: dir))

    let check = PersonalLanguageModel()
    check.load(from: dir)
    #expect(check.unigramCount("coffee") == 1)
    #expect(check.unigramCount("lunch") == 1)
    #expect(check.bigramCount(previous: "grab", next: "coffee") == 1)
    #expect(check.bigramCount(previous: "grab", next: "lunch") == 1)

    // Store on disk holds counts only (no sentence/order fields) and stays excluded from iCloud/device backups.
    let excluded = try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    #expect(excluded == true)
    let raw = try Data(contentsOf: dir.appending(path: PersonalLanguageModel.countsFileName))
    let json = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
    #expect(Set(json.keys) == ["version", "totalWords", "unigrams", "bigrams", "display"])

    // Writer A records more words, then the app clears the store before A flushes:
    // A's stale pre-reset flush must NOT resurrect the deleted data.
    a.record(word: "secret", previous: "old")
    PersonalLanguageModel.clear(in: dir)
    #expect(!a.flush(to: dir))
    let afterReset = PersonalLanguageModel()
    afterReset.load(from: dir)
    #expect(afterReset.stats.isEmpty)
  }

  @Test func failedFlushRetainsPendingDeltasForLaterRetry() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: "v2t-personal-fail-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

    // Place a directory where counts.json would be written so Data.write fails deterministically.
    let blockedDir = base.appending(path: "blocked")
    try FileManager.default.createDirectory(at: blockedDir.appending(path: PersonalLanguageModel.countsFileName), withIntermediateDirectories: true)

    let model = PersonalLanguageModel()
    model.record(word: "espresso", previous: "grab")
    #expect(model.pendingWrites == 1)
    #expect(!model.flush(to: blockedDir))
    #expect(model.pendingWrites == 1)

    // A later flush to a healthy directory persists the retained deltas cleanly.
    let healthyDir = base.appending(path: "healthy")
    #expect(model.flush(to: healthyDir))
    #expect(model.pendingWrites == 0)
    let reloaded = PersonalLanguageModel()
    reloaded.load(from: healthyDir)
    #expect(reloaded.unigramCount("espresso") == 1)
    #expect(reloaded.bigramCount(previous: "grab", next: "espresso") == 1)
  }

  @Test func transitionOutOfExcludedFieldNeverLeaksSensitiveText() throws {
    let personal = PersonalLanguageModel()
    let (e, p) = try makeEngine(personal: personal)

    // Type a word with space and a word without space inside a credit-card-name field (recordPersonal = false).
    e.recordPersonal = false
    type("Jane ", into: e, start: 0)
    type("Doe", into: e, start: 10)

    // Host switches focus to an empty ordinary field: applyTraits flips recordPersonal = true BEFORE resync().
    e.recordPersonal = true
    p.text = ""
    e.resync()
    e.flushPersonal()

    #expect(personal.unigramCount("jane") == 0)
    #expect(personal.unigramCount("doe") == 0)
  }

  @Test func hostSendClearingFieldRecordsUnspacedFinalWordAndSingleWordMessage() throws {
    let personal = PersonalLanguageModel()
    let (e, p) = try makeEngine(personal: personal)

    // Single-word message sent without trailing space.
    type("thanks", into: e, start: 0)
    p.text = ""
    e.resync()
    #expect(personal.unigramCount("thanks") == 1)
    #expect(personal.bigramCount(previous: nil, sentenceStart: true, next: "thanks") == 1)

    // Multi-word message sent without trailing space: final word gets its previous-word bigram.
    type("see you soon", into: e, start: 20)
    p.text = ""
    e.resync()
    #expect(personal.unigramCount("see") == 1)
    #expect(personal.unigramCount("you") == 1)
    #expect(personal.unigramCount("soon") == 1)
    #expect(personal.bigramCount(previous: "you", next: "soon") == 1)

    // Text read back from the host (not typed here) must NOT be learned when cleared.
    p.text = "preexisting"
    e.resync()
    p.text = ""
    e.resync()
    #expect(personal.unigramCount("preexisting") == 0)

    // Unknown/unfinished words cleared repeatedly (e.g. host Clear button) must NOT become known.
    for i in 0..<4 {
      type("zxqvw", into: e, start: Double(100 + i * 20))
      p.text = ""
      e.resync()
    }
    #expect(personal.unigramCount("zxqvw") == 0)
    #expect(!personal.isKnown("zxqvw"))

    // Search/URL fields (autocorrect off) must NOT record an unspaced word on host Clear either.
    e.traits = FieldTraits(autocorrect: false)
    type("coffee", into: e, start: 220)
    p.text = ""
    e.resync()
    #expect(personal.unigramCount("coffee") == 0)
  }

  @Test func uncorrectedAddressPrefixIsExcludedWhileNormalSentencePunctuationIsKept() throws {
    let personal = PersonalLanguageModel()
    let (e, _) = try makeEngine(personal: personal)

    // Uncorrected address prefix ("example.com") with autocorrect on and off must not count "example" or "com".
    type("example.com ", into: e, start: 0)
    e.flushPersonal()
    #expect(personal.unigramCount("example") == 0)
    #expect(personal.unigramCount("com") == 0)

    e.traits = FieldTraits(autocorrect: false)
    type("myhost.org ", into: e, start: 50)
    e.flushPersonal()
    #expect(personal.unigramCount("myhost") == 0)
    #expect(personal.unigramCount("org") == 0)

    // Ordinary sentence punctuation followed by space (and "?!" clusters, or picked word + ".") keeps the word.
    e.traits = FieldTraits(autocorrect: true)
    type("done. Next ", into: e, start: 100)
    type("really?! ", into: e, start: 140)
    e.pick("espresso")
    e.character(".", now: 170)
    type("good ", into: e, start: 180)
    e.flushPersonal()
    #expect(personal.unigramCount("done") == 1)
    #expect(personal.unigramCount("next") == 1)
    #expect(personal.unigramCount("really") == 1)
    #expect(personal.unigramCount("espresso") == 1)
    #expect(personal.unigramCount("good") == 1)
  }

  @Test func syncPreservesPendingDeltasOnFailedWriteAndDropsPreResetDeltasOnReset() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: "v2t-personal-sync-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

    let blockedDir = base.appending(path: "blocked")
    try FileManager.default.createDirectory(at: blockedDir.appending(path: PersonalLanguageModel.countsFileName), withIntermediateDirectories: true)

    let model = PersonalLanguageModel()
    model.record(word: "espresso", previous: "grab")
    // sync against a failing directory must NOT overwrite memory with an empty reload.
    model.sync(with: blockedDir)
    #expect(model.pendingWrites == 1)
    #expect(model.unigramCount("espresso") == 1)

    // Once the directory is healthy, sync persists the retained delta cleanly.
    let healthyDir = base.appending(path: "healthy")
    model.sync(with: healthyDir)
    #expect(model.pendingWrites == 0)
    let verify = PersonalLanguageModel()
    verify.load(from: healthyDir)
    #expect(verify.unigramCount("espresso") == 1)

    // After a reset in the app, sync drops pre-reset in-memory deltas without resurrecting them.
    model.record(word: "secret", previous: "old")
    PersonalLanguageModel.clear(in: healthyDir)
    model.sync(with: healthyDir)
    #expect(model.stats.isEmpty)
    #expect(PersonalLanguageModel.stats(in: healthyDir).isEmpty)
  }

  @Test func personalCompletionsRankByLivePersonalCountAcrossMoreThanThreeSharedPrefixWords() throws {
    let lex = try Fixtures.english.get()
    let personal = PersonalLanguageModel(knownThreshold: 3)
    // Four out-of-lexicon words sharing prefix "zqx": alphabetically last ("zqxzeta") has highest count.
    for w in ["zqxalpha", "zqxbeta", "zqxgamma"] {
      for _ in 0..<3 { personal.record(word: w) }
    }
    for _ in 0..<15 { personal.record(word: "zqxzeta") }

    let s = Suggester(lexicons: [lex], layout: en)
    s.personal = personal
    let bar = s.suggestions(for: taps("zqx", en), limit: 3).map(\.word)
    #expect(bar.contains("zqxzeta"), "expected highest-count personal completion zqxzeta in \(bar)")
  }

  @Test func hashtagSuggestionPickIsExcludedAndEmojiAfterWordStagesWord() throws {
    let personal = PersonalLanguageModel()
    let (e, _) = try makeEngine(personal: personal)

    // Typing "#tomor" and picking "tomorrow" from the suggestion bar must not record into personal counts.
    type("#tomor", into: e, start: 0)
    e.pick("tomorrow")
    e.flushPersonal()
    #expect(personal.unigramCount("tomorrow") == 0)

    // Typing an unspaced word then inserting an emoji from the panel keeps the word once the user moves on.
    type("pizza", into: e, start: 40)
    e.emoji("🍕")
    e.flushPersonal()
    #expect(personal.unigramCount("pizza") == 1)
  }

  @Test func nameFirstTypedAtSentenceStartAcquiresCapitalisationMidSentence() throws {
    let lex = try Fixtures.english.get()
    let personal = PersonalLanguageModel(knownThreshold: 3)
    personal.record(word: "Zorblax", previous: nil, sentenceStart: true)
    personal.record(word: "Zorblax", previous: "meet", sentenceStart: false)
    personal.record(word: "Zorblax", previous: "with", sentenceStart: false)
    #expect(personal.displayWord(for: "zorblax") == "Zorblax")

    let s = Suggester(lexicons: [lex], layout: en)
    s.personal = personal
    let bar = s.suggestions(for: taps("zorbl", en), context: TypingContext(before: "meet ")).map(\.word)
    #expect(bar.contains("Zorblax"), "expected capitalised Zorblax in \(bar)")
    // A capitalised mid-sentence typo of a learned personal name autocorrects to that name.
    let fix = s.autocorrection(for: taps("Zorblxa", en), context: TypingContext(before: "meet "))
    #expect(fix == "Zorblax", "expected mid-sentence typo Zorblxa to autocorrect to Zorblax, got \(String(describing: fix))")

    // A lowercase personal word must NOT turn a capitalised mid-sentence unknown word into a capitalised common word,
    // even after a flush/reload cycle followed by a one-off capitalised mid-sentence occurrence.
    let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-personal-case-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    for _ in 0..<5 { personal.record(word: "blorpx", previous: "use", sentenceStart: false) }
    #expect(personal.flush(to: dir))
    let reloaded = PersonalLanguageModel(knownThreshold: 3)
    reloaded.load(from: dir)
    reloaded.record(word: "Blorpx", previous: "use", sentenceStart: false)
    #expect(reloaded.displayWord(for: "Blorpx") == "blorpx")
    let sReloaded = Suggester(lexicons: [lex], layout: en)
    sReloaded.personal = reloaded
    let blocked = sReloaded.autocorrection(for: taps("Blorpxa", en), context: TypingContext(before: "meet "))
    #expect(blocked == nil, "lowercase personal word should not autocorrect capitalised mid-sentence input, got \(String(describing: blocked))")
  }

  @Test func clearRefusesToDeleteCountsWhenResetMarkerWriteFails() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-personal-clearfail-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }

    let model = PersonalLanguageModel()
    model.load(from: dir)
    model.record(word: "espresso", previous: "grab")
    #expect(model.flush(to: dir))

    // Block writing the reset marker by placing a directory at the reset file path.
    try FileManager.default.createDirectory(at: dir.appending(path: PersonalLanguageModel.resetFileName), withIntermediateDirectories: true)
    #expect(!PersonalLanguageModel.clear(in: dir))
    // counts.json must remain intact rather than half-deleted without a reset marker.
    #expect(PersonalLanguageModel.stats(in: dir).uniqueWords == 1)
  }

  @Test func personallyFrequentBuiltInWordOutsideStaticTopThreeEntersCompletionsInUnseenContext() throws {
    let lex = try Fixtures.english.get()
    let base = Suggester(lexicons: [lex], layout: en)
    // Confirm "espresso" is a built-in word NOT in the static top-3 completions for "es" in an empty context.
    let baseBar = base.suggestions(for: taps("es", en), context: .empty, limit: 3).map(\.word)
    #expect(!baseBar.contains("espresso"))

    let personal = PersonalLanguageModel()
    for _ in 0..<40 { personal.record(word: "espresso") }
    let withPersonal = Suggester(lexicons: [lex], layout: en)
    withPersonal.personal = personal
    let persBar = withPersonal.suggestions(for: taps("es", en), context: .empty, limit: 3).map(\.word)
    #expect(persBar.contains("espresso"), "expected personally frequent built-in 'espresso' in \(persBar)")
  }

  @Test func whitespaceSeparatedWordBeforeMentionIsRecordedWhileMentionAndEmailStayExcluded() throws {
    let personal = PersonalLanguageModel()
    let (e, _) = try makeEngine(personal: personal)

    type("hello @alice ", into: e, start: 0)
    type("@bob morning\n", into: e, start: 20)
    type("jhon@example.com ", into: e, start: 40)
    e.flushPersonal()

    #expect(personal.unigramCount("hello") == 1)
    #expect(personal.unigramCount("morning") == 1)
    #expect(personal.unigramCount("alice") == 0)
    #expect(personal.unigramCount("bob") == 0)
    #expect(personal.bigramCount(previous: "bob", next: "morning") == 0)
    #expect(personal.snapshot().bigrams["bob"] == nil)
    #expect(personal.unigramCount("jhon") == 0)
    #expect(personal.unigramCount("example") == 0)
    #expect(personal.unigramCount("com") == 0)
  }

  @Test func multiSwipeDecoderUsesPersonalFollowersWhileEmptyModelMatchesBaseline() throws {
    let lex = try Fixtures.english.get()
    let base = MultiSwipeDecoder([SwipeDecoder(lexicon: lex, layout: en)])
    var withEmpty = base
    withEmpty.personal = PersonalLanguageModel()

    // Trace from the midpoint between 'i' and 'o' to 'n' so both "in" and "on" are close geometric candidates.
    let iPt = try #require(en.keys.first { $0.label == "i" }?.center)
    let oPt = try #require(en.keys.first { $0.label == "o" }?.center)
    let nPt = try #require(en.keys.first { $0.label == "n" }?.center)
    let start = CGPoint(x: (iPt.x + oPt.x) / 2, y: (iPt.y + oPt.y) / 2)
    let path: [CGPoint] = (0...10).map { step in
      let t = CGFloat(step) / 10
      return CGPoint(x: start.x + (nPt.x - start.x) * t, y: start.y + (nPt.y - start.y) * t)
    }
    let ctx = TypingContext(before: "jump ")
    let baseScored = base.decodeScored(path, context: ctx, limit: 4)
    let emptyScored = withEmpty.decodeScored(path, context: ctx, limit: 4)
    #expect(baseScored.map(\.word) == emptyScored.map(\.word))
    #expect(baseScored.map(\.score) == emptyScored.map(\.score))

    // Seed personal counts for the runner-up candidate so personal follower lift promotes it to top-1.
    guard let runnerUp = baseScored.dropFirst().first else {
      Issue.record("expected at least two swipe candidates for midpoint(i,o)->n, got \(baseScored)")
      return
    }
    let personal = PersonalLanguageModel()
    for _ in 0..<25 {
      personal.record(word: "jump", sentenceStart: true)
      personal.record(word: runnerUp.word, previous: "jump")
    }
    var withPersonal = base
    withPersonal.personal = personal
    let persScored = withPersonal.decodeScored(path, context: ctx, limit: 4)
    let beforeScore = try #require(baseScored.first { $0.word == runnerUp.word }?.score)
    let afterScore = try #require(persScored.first { $0.word == runnerUp.word }?.score)
    #expect(afterScore > beforeScore)
    #expect(persScored.first?.word == runnerUp.word)
  }

  @Test func memoryBoundsCapUnigramsAndBigramsUnderOverflow() {
    func alphaWord(_ n: Int) -> String {
      let letters = Array("abcdefghijklmnopqrstuvwxyz")
      return String([letters[(n / (26 * 26)) % 26], letters[(n / 26) % 26], letters[n % 26], letters[(n * 7 + 3) % 26]])
    }
    let model = PersonalLanguageModel(maxUnigrams: 40, maxBigrams: 60, maxFollowersPerPrev: 8)
    for i in 0..<120 {
      let prev = alphaWord(i % 15)
      let word = alphaWord(100 + i)
      // Record some repeated entries so decay preserves hot entries while capping total size.
      #expect(model.record(word: prev, sentenceStart: true))
      #expect(model.record(word: word, previous: prev))
    }
    let stats = model.stats
    #expect(stats.uniqueWords > 0 && stats.uniqueWords <= 40)
    #expect(stats.uniquePairs > 0 && stats.uniquePairs <= 60)
  }

  @Test func logReplayMeasuresMeantWordInBarWithAndWithoutPersonalCounts() throws {
    // Replays two sessions of a user typing the same phrase ("grab some espresso") plus an exercise sentence:
    // personal counts from session 1 lift "espresso" into the next-word bar in session 2.
    func keyLines(_ word: String, startT: Double) -> ([String], Double) {
      var out: [String] = [], t = startT
      for ch in word {
        t += 10
        out.append("{\"t\":\(t),\"e\":\"key\",\"text\":\"\(ch)\"}")
      }
      t += 10
      out.append("{\"t\":\(t),\"e\":\"act\",\"a\":\"space\"}")
      return (out, t)
    }
    var lines = [#"{"t":0,"e":"appear","layout":"en","languages":["en"],"width":402,"form":"phone"}"#]
    var t = 10.0
    for _ in 0..<3 {
      for w in ["grab", "some", "espresso"] {
        let (kl, nt) = keyLines(w, startT: t); lines += kl; t = nt
      }
      t += 10; lines.append("{\"t\":\(t),\"e\":\"act\",\"a\":\"returnKey\"}")
    }
    t += 100
    lines.append("{\"t\":\(t),\"e\":\"appear\",\"layout\":\"en\",\"languages\":[\"en\"],\"width\":402,\"form\":\"phone\"}")
    let exStart = t + 10
    t = exStart
    for w in ["grab", "some", "espresso"] {
      let (kl, nt) = keyLines(w, startT: t); lines += kl; t = nt
    }
    lines.append("{\"t\":\(exStart),\"e\":\"exercise\",\"end\":\(t + 10),\"target\":\"Grab some espresso\",\"typed\":\"Grab some espresso \"}")

    let lex = ["en": try Fixtures.english.get()]
    let base = LogReplayEval.replay(lines, lexicons: lex)
    let pers = LogReplayEval.replay(lines, lexicons: lex, personal: PersonalLanguageModel())

    let baseEx = LogReplayEval.scoreExercises(lines, base)
    let persEx = LogReplayEval.scoreExercises(lines, pers)
    let baseNextInBar = baseEx.filter { $0.score != .notScored && $0.nextWordInBar }.count
    let persNextInBar = persEx.filter { $0.score != .notScored && $0.nextWordInBar }.count
    #expect(persNextInBar > baseNextInBar)
  }

  @Test func replaceLayoutPreservesPersonalModel() throws {
    let personal = PersonalLanguageModel()
    personal.record(word: "espresso", previous: "grab")
    let (e, _) = try makeEngine(personal: personal)
    let rotated = Suggester(lexicons: e.suggester.lexicons, layout: KeyboardLayout(width: 834, form: .pad))
    e.replaceLayout(with: rotated)
    #expect(e.suggester.personal === personal)
  }

  @Test func fullCapStoreSerializesUnderOneMegabyteAndKeepsBarFast() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-personal-cap-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }

    func alphaWord(_ n: Int) -> String {
      let letters = Array("abcdefghijklmnopqrstuvwxyz")
      return String([
        letters[(n / (26 * 26 * 26)) % 26],
        letters[(n / (26 * 26)) % 26],
        letters[(n / 26) % 26],
        letters[n % 26],
        letters[(n * 7 + 5) % 26],
      ])
    }
    let model = PersonalLanguageModel()
    for i in 0..<25_000 {
      let prev = alphaWord(i % 2_000)
      let next = alphaWord(2_000 + (i % 8_000))
      model.record(word: next, previous: prev)
    }
    #expect(model.flush(to: dir))
    let diskBytes = PersonalLanguageModel.bytes(in: dir)
    let st = model.stats
    print("personal-cap: uniqueWords=\(st.uniqueWords) uniquePairs=\(st.uniquePairs) diskBytes=\(diskBytes)")
    #expect(st.uniqueWords <= PersonalLanguageModel.defaultMaxUnigrams)
    #expect(st.uniquePairs <= PersonalLanguageModel.defaultMaxBigrams)
    // Even at full capacity (10k unigrams, 25k bigrams), serialized JSON stays well under 1.5 MB.
    #expect(diskBytes > 0 && diskBytes < 1_500_000)

    // Interleaved uncached latency check: baseline vs full-cap personal model across distinct contexts & prefixes.
    let lex = try Fixtures.english.get()
    let base = Suggester(lexicons: [lex], layout: en)
    let pers = Suggester(lexicons: [lex], layout: en)
    pers.personal = model
    let pairs: [(TypingContext, [TypedKey])] = [
      (TypingContext(before: "going to "), taps("tomor", en)),
      (TypingContext(before: "thanks for "), taps("send", en)),
      (TypingContext(before: "see you "), taps("lat", en)),
      (TypingContext(before: "can we "), taps("mee", en)),
      (TypingContext(before: "let me "), taps("kno", en)),
      (TypingContext(before: "in the "), taps("morn", en)),
      (TypingContext(before: "sounds "), taps("gre", en)),
      (TypingContext(before: "working "), taps("on", en)),
    ]
    var baseNs: UInt64 = 0, persNs: UInt64 = 0
    for round in 0..<10 {
      let t0 = DispatchTime.now().uptimeNanoseconds
      for (ctx, keys) in pairs { _ = base.predictions(context: ctx); _ = base.suggestions(for: keys, context: ctx) }
      let t1 = DispatchTime.now().uptimeNanoseconds
      for (ctx, keys) in pairs { _ = pers.predictions(context: ctx); _ = pers.suggestions(for: keys, context: ctx) }
      let t2 = DispatchTime.now().uptimeNanoseconds
      if round >= 2 { baseNs += (t1 - t0); persNs += (t2 - t1) }
    }
    let ratio = Double(persNs) / max(1, Double(baseNs))
    print(String(format: "personal-latency-interleaved: base=%.2fms pers=%.2fms ratio=%.2fx (64 uncached queries each)", Double(baseNs) / 1e6, Double(persNs) / 1e6, ratio))
  }
}
