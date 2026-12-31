import Foundation
import Testing
@testable import V2T
import V2TSpeech

/// Leaving mid-dictation never loses it (#273). Closing the keyboard while it records (an app switch, the keyboard
/// swiped away) used to cancel the dictation, and iOS taking the app's microphone mid-dictation dropped it too. Now the
/// recording is kept in the App Group with an unfinished History entry before anything is transcribed; the finished
/// text replaces that entry, and the app transcribes any the keyboard could not finish.
@Suite(.serialized) @MainActor struct UnfinishedDictationTests {
  let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-unfinished-\(UUID().uuidString)")
  var inbox: URL { dir.appending(path: "inbox.jsonl") }
  var audio: URL { dir.appending(path: "audio") }
  let defaults: UserDefaults = {
    let d = UserDefaults(suiteName: "v2t-unfinished-tests")!
    d.removePersistentDomain(forName: "v2t-unfinished-tests")
    return d
  }()

  func keyboard(_ speech: WordsSpeech, seconds: Double = 2, source: AudioSource? = nil, inbox: URL? = nil) throws -> (LocalDictation, LocalDictationTests.Box) {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let words = PersonalDictionary(file: dir.appending(path: "dictionary.txt"))
    try words.save(PersonalDictionary.header)
    let d = LocalDictation(source: source ?? KeyboardMic(seconds: seconds), speech: SpeechLoader(model: speech, language: { "en" }, defaults: defaults),
                           dictionary: words, cleaner: { nil }, inbox: inbox ?? self.inbox, audio: audio, language: { "en" })
    let box = LocalDictationTests.Box()
    d.onText = { box.texts.append($0) }
    d.onError = { box.errors.append($0) }
    return (d, box)
  }

  func waitUntilIdle(_ d: LocalDictation) async throws {
    let deadline = Date().addingTimeInterval(10)
    while d.state != .idle, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(d.state == .idle)
  }

  var recordings: [String] { (try? FileManager.default.contentsOfDirectory(atPath: audio.path)) ?? [] }

  // MARK: the keyboard

  /// The keyboard closes mid-dictation: before any transcription its recording and an unfinished entry are on disk
  /// (iOS may end the keyboard there), then the text replaces the entry and the recording goes.
  @Test func closingTheKeyboardWhileListeningKeepsTheDictation() async throws {
    let speech = WordsSpeech("left the app mid sentence", holdLoad: true)
    let (d, _) = try keyboard(speech)

    d.start()
    d.keyboardClosed()
    let waiting = KeyboardDictationInbox.read(from: inbox)
    let recorded = recordings
    let samples = waiting.first?.audio.flatMap { UnfinishedAudio.read($0, in: audio)?.count }
    await speech.releaseLoad()
    try await waitUntilIdle(d)

    #expect(waiting.count == 1)
    #expect(waiting.first?.isUnfinished == true)
    #expect(samples == 32_000)
    #expect(recorded.count == 1)
    let kept = KeyboardDictationInbox.read(from: inbox)
    #expect(kept.map(\.text) == ["left the app mid sentence"])
    #expect(kept.map(\.id) == waiting.map(\.id))
    #expect(kept.first?.isUnfinished == false)
    #expect(recordings == [])
  }

  /// A recording whose entry could not be written (a full disk) is kept, and History still finds it by its name.
  @Test func aRecordingWithNoEntryIsStillFound() async throws {
    let speech = WordsSpeech("no room for this one", holdLoad: true)
    let (d, _) = try keyboard(speech, inbox: dir.appending(path: "missing/inbox.jsonl"))

    d.start()
    d.keyboardClosed()
    await speech.releaseLoad()
    try await waitUntilIdle(d)  // its text could not be written either: the recording stays
    let history = History(file: dir.appending(path: "h.json"), inbox: inbox, audio: audio)
    history.takeKeyboardDictations()

    #expect(recordings.count == 1)
    #expect(history.items.count == 1)
    #expect(history.items.first?.isUnfinished == true)
    #expect(history.items.first?.language == "en")
    #expect(history.items.first.flatMap { UnfinishedAudio.read($0.audio ?? "", in: audio)?.count } == 32_000)
  }

  /// A keyboard that cannot transcribe it (the model fails to load there) leaves it unfinished, with its recording.
  @Test func aRecordingTheKeyboardCouldNotTranscribeStaysUnfinished() async throws {
    let (d, box) = try keyboard(WordsSpeech("never heard", loadFails: true))

    d.start()
    d.keyboardClosed()
    try await waitUntilIdle(d)

    let kept = KeyboardDictationInbox.read(from: inbox)
    #expect(kept.count == 1)
    #expect(kept.first?.isUnfinished == true)
    #expect(recordings.count == 1)
    #expect(box.errors == [LocalDictation.keptMessage])
  }

  /// Done keeps the recording too until its text is in, and silence or Cancel leaves nothing behind.
  @Test func silenceAndCancelLeaveNoRecordingBehind() async throws {
    let (silent, _) = try keyboard(WordsSpeech(""))
    silent.start()
    silent.stop()
    try await waitUntilIdle(silent)
    #expect(KeyboardDictationInbox.read(from: inbox) == [])
    #expect(recordings == [])

    let speech = WordsSpeech("cancelled", holdLoad: true)
    let (cancelled, box) = try keyboard(speech)
    cancelled.start()
    cancelled.keyboardClosed()
    #expect(recordings.count == 1)
    cancelled.cancel()
    await speech.releaseLoad()
    try await Task.sleep(for: .milliseconds(300))
    #expect(KeyboardDictationInbox.read(from: inbox) == [])
    #expect(recordings == [])
    #expect(box.texts == [])
  }

  // MARK: History

  /// The finished entry replaces the unfinished one with its id, whichever order they reach History in.
  @Test func historyReplacesAnUnfinishedEntryWithItsText() throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let id = UUID(), at = Date(timeIntervalSince1970: 1_000)
    let unfinished = Dictation(id: id, text: "", date: at, language: "en", audio: "\(id).wav")
    let done = Dictation(id: id, text: "done", date: at.addingTimeInterval(2), language: "en")
    let history = History(file: dir.appending(path: "h.json"), inbox: inbox, audio: audio)

    KeyboardDictationInbox.append(unfinished, to: inbox, announce: false)
    history.takeKeyboardDictations()
    let first = history.items
    KeyboardDictationInbox.append(done, to: inbox)
    KeyboardDictationInbox.append(unfinished, to: inbox, announce: false)  // a late copy never undoes the text
    history.takeKeyboardDictations()

    #expect(first == [unfinished])
    #expect(History(file: dir.appending(path: "h.json")).items == [done])
  }

  /// History takes the inbox, then acknowledges what it took. A finished entry the keyboard appends in between stays
  /// for the next take; a taken finished entry also clears its unfinished line.
  @Test func acknowledgingKeepsWhatTheKeyboardWroteAfterTheRead() throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let id = UUID(), at = Date(timeIntervalSince1970: 1_000)
    let unfinished = Dictation(id: id, text: "", date: at, language: "en", audio: "\(id).wav")
    let done = Dictation(id: id, text: "done", date: at, language: "en")
    KeyboardDictationInbox.append(unfinished, to: inbox, announce: false)

    let taken = KeyboardDictationInbox.read(from: inbox)
    KeyboardDictationInbox.append(done, to: inbox, announce: false)  // the keyboard finishes mid-take
    KeyboardDictationInbox.acknowledge(taken, in: inbox)
    #expect(KeyboardDictationInbox.read(from: inbox) == [done])

    KeyboardDictationInbox.append(unfinished, to: inbox, announce: false)  // a late unfinished copy
    KeyboardDictationInbox.acknowledge([done], in: inbox)
    #expect(KeyboardDictationInbox.read(from: inbox) == [])
  }

  /// The keyboard deletes a recording only once its text is written, so it must know when a write failed.
  @Test func appendSaysWhetherItWrote() throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let d = Dictation(text: "x", date: Date(), language: "en")
    #expect(KeyboardDictationInbox.append(d, to: inbox, announce: false))
    #expect(!KeyboardDictationInbox.append(d, to: dir.appending(path: "missing/inbox.jsonl"), announce: false))
  }

  /// Deleting an unfinished dictation, or clearing History, deletes its recording.
  @Test func deleteAndClearDeleteTheRecording() throws {
    let a = UUID(), b = UUID()
    let history = History(file: dir.appending(path: "h.json"), inbox: inbox, audio: audio)
    var names: [String] = []
    for id in [a, b] {
      let name = try #require(UnfinishedAudio.write([Float](repeating: 0.1, count: 8_000), id: id, language: "en", in: audio))
      try history.add(Dictation(id: id, text: "", date: Date(), language: "en", audio: name))
      names.append(name)
    }
    #expect(history.bytes > 2 * 16_000)

    try history.delete(a)
    #expect(recordings == [names[1]])
    try history.clear()
    #expect(recordings == [])
  }

  @Test func aRecordingReadsBackAsItWasWritten() throws {
    let samples: [Float] = [0, 0.5, -0.5, 1, -1, 2]
    let name = try #require(UnfinishedAudio.write(samples, id: UUID(), language: "en", in: audio))

    let back = try #require(UnfinishedAudio.read(name, in: audio))

    #expect(back.count == samples.count)
    for (x, y) in zip(back, [0, 0.5, -0.5, 1, -1, 1] as [Float]) { #expect(abs(x - y) < 0.0001) }
    #expect(UnfinishedAudio.seconds(name, in: audio) == 6.0 / 16_000)
  }

  // MARK: the app

  func service(_ speech: StubSpeech, recorder: AudioSource = StoppedAudio()) throws -> DictationService {
    let model = dir.appending(path: "Models/model")
    try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 1_000).write(to: model.appending(path: "vocab.json"))
    let store = ModelStore(modelFolder: model, folders: [dir.appending(path: "Models")]) { ModelStore.hasAll(["vocab.json"], in: $0) }
    let s = DictationService(
      recommendation: .choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false)),
      history: History(file: dir.appending(path: "h.json"), audio: audio), dictionary: PersonalDictionary(file: dir.appending(path: "d.txt")),
      recorder: recorder, store: store, engine: speech, defaults: defaults)
    s.refreshModelStorage()
    return s
  }

  /// The app transcribes an unfinished dictation the keyboard left: in pieces, in its place, and deletes the recording.
  @Test func theAppTranscribesAnUnfinishedDictation() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech)
    let id = UUID(), at = Date(timeIntervalSince1970: 1_000)
    let name = try #require(UnfinishedAudio.write(StoppedAudio().samples, id: id, language: "en", in: audio))
    let other = Dictation(text: "earlier", date: at.addingTimeInterval(-60), language: "en")
    try dictation.history.add(other)
    try dictation.history.add(Dictation(id: id, text: "", date: at, language: "en", audio: name))

    await speech.holdTheNextLoad()
    let task = Task { await dictation.resumeUnfinished() }
    let deadline = Date().addingTimeInterval(5)
    while !(await speech.isHeld), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(dictation.resumeProgress?.label(at: Date().addingTimeInterval(2)) == "Loading model…")
    await speech.release()
    _ = await task.value
    #expect(dictation.resumeProgress == nil)

    let items = History(file: dir.appending(path: "h.json")).items
    #expect(items.map(\.text) == ["<208800> <192000> <231200>", "earlier"])
    #expect(items.first?.id == id)
    #expect(items.first?.date == at)
    #expect(items.first?.isUnfinished == false)
    #expect(items.first?.timings?.audio == Double(StoppedAudio().samples.count) / 16_000)
    #expect(recordings == [])
    #expect(dictation.resuming == nil)
  }

  /// While the keyboard still holds the model it may be finishing the dictation itself: the app leaves it for later.
  @Test func theAppWaitsWhileTheKeyboardHoldsTheModel() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech)
    let id = UUID()
    let name = try #require(UnfinishedAudio.write([Float](repeating: 0.1, count: 16_000), id: id, language: "en", in: audio))
    try dictation.history.add(Dictation(id: id, text: "", date: Date(), language: "en", audio: name))
    defaults.set(Date().timeIntervalSince1970 - 10, forKey: DictationChannel.keyboardLoadingKey)

    let busy = await dictation.resumeUnfinished()
    #expect(busy == .keyboardBusy)
    #expect(dictation.history.items.first?.isUnfinished == true)
    #expect(await speech.decodes == [])

    // a keyboard iOS suspended stops writing its mark: past a minute the app transcribes it itself
    defaults.set(Date().timeIntervalSince1970 - 70, forKey: DictationChannel.keyboardLoadingKey)
    let done = await dictation.resumeUnfinished()
    #expect(done == .done)
    #expect(dictation.history.items.first?.isUnfinished == false)
  }

  /// Transcribe on a card starts with that dictation, and one that fails keeps its recording and error while the rest
  /// are still transcribed.
  @Test func transcribeStartsWithTheTappedCardAndGoesPastAFailure() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech)
    let older = UUID(), newer = UUID(), at = Date(timeIntervalSince1970: 1_000)
    let a = try #require(UnfinishedAudio.write([Float](repeating: 0.1, count: 16_000), id: older, language: "en", in: audio))
    let b = try #require(UnfinishedAudio.write([Float](repeating: 0.1, count: 24_000), id: newer, language: "en", in: audio))
    try dictation.history.add(Dictation(id: older, text: "", date: at, language: "en", audio: a))
    try dictation.history.add(Dictation(id: newer, text: "", date: at.addingTimeInterval(60), language: "en", audio: b))
    await speech.failDecodes(of: 16_000)

    let result = await dictation.resumeUnfinished(first: older)

    #expect(result == .done)
    #expect(await speech.decodes.first == 16_000)
    #expect(await speech.decodes.last == 24_000)
    let items = History(file: dir.appending(path: "h.json")).items
    #expect(items.map(\.id) == [newer, older])
    #expect(items.map(\.isUnfinished) == [false, true])
    #expect(dictation.resumeErrors[older] != nil)
    #expect(dictation.resumeErrors[newer] == nil)
    #expect(recordings == [a])
  }

  /// The keyboard finishes one while the app transcribes another: the app leaves the keyboard's text alone.
  @Test func aDictationTheKeyboardFinishesMeanwhileKeepsItsText() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech)
    let older = UUID(), newer = UUID(), at = Date(timeIntervalSince1970: 1_000)
    let a = try #require(UnfinishedAudio.write([Float](repeating: 0.1, count: 16_000), id: older, language: "en", in: audio))
    let b = try #require(UnfinishedAudio.write([Float](repeating: 0.1, count: 24_000), id: newer, language: "en", in: audio))
    try dictation.history.add(Dictation(id: older, text: "", date: at, language: "en", audio: a))
    try dictation.history.add(Dictation(id: newer, text: "", date: at.addingTimeInterval(60), language: "en", audio: b))
    await speech.holdTheNextDecode()

    let run = Task { await dictation.resumeUnfinished(first: older) }
    await speech.waitUntilHeld()
    let keyboards = Dictation(id: newer, text: "from the keyboard", date: at.addingTimeInterval(60), language: "en")
    try dictation.history.finish(keyboards)  // as History takes it from the inbox
    await speech.release()
    _ = await run.value

    #expect(await speech.decodes == [16_000])
    #expect(History(file: dir.appending(path: "h.json")).items.map(\.text) == ["from the keyboard", "<16000>"])
    #expect(recordings == [])
  }

  /// iOS takes the microphone mid-dictation (a call, Siri): what was recorded is transcribed and kept, not dropped.
  @Test func losingTheMicrophoneWhileListeningKeepsTheDictation() async throws {
    let speech = StubSpeech()
    let audio = StoppedAudio()
    let dictation = try service(speech, recorder: audio)
    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()

    dictation.audioLost()
    let deadline = Date().addingTimeInterval(10)
    while dictation.pendingTranscriptions > 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }

    #expect(audio.running == false)
    #expect(dictation.history.items.map(\.text) == ["<208800> <192000> <231200>"])
    #expect(dictation.state == .needsApp)
  }

  func waitForTheWork(_ dictation: DictationService) async throws {
    let deadline = Date().addingTimeInterval(10)
    while dictation.pendingTranscriptions > 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(dictation.pendingTranscriptions == 0)
  }

  func waitForASave() async throws {
    let deadline = Date().addingTimeInterval(10)
    while recordings.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(recordings.count == 1)
  }

  /// A full disk, as far as the recording can tell: nothing in the folder can be written.
  func setWritable(_ writable: Bool) throws {
    for f in recordings {
      try FileManager.default.setAttributes([.posixPermissions: writable ? 0o644 : 0o444], ofItemAtPath: audio.appending(path: f).path)
    }
    try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: audio.path)
  }

  /// Recording, with the first two seconds saved to disk.
  func recordingSavedSoFar(_ speech: StubSpeech) async throws -> DictationService {
    let dictation = try service(speech, recorder: RecordingAudio())
    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()
    try await waitForASave()
    return dictation
  }

  /// iOS ends v2t mid-dictation: the next launch finds what was recorded and transcribes it.
  @Test func aRecordingIOSCutsShortIsTranscribedAtTheNextLaunch() async throws {
    let first = try await recordingSavedSoFar(StubSpeech())

    let relaunched = try service(StubSpeech())  // with `first` never stopped, as if iOS had ended it
    relaunched.history.takeKeyboardDictations()
    let found = relaunched.history.items
    await relaunched.resumeUnfinished()

    #expect(found.map(\.isUnfinished) == [true])
    #expect(relaunched.history.items.map(\.text) == ["<32000>"])
    #expect(relaunched.history.items.map(\.id) == found.map(\.id))
    #expect(recordings == [])
    first.coolDown()
  }

  /// Opening v2t mid-dictation does not take the recording being made for one left unfinished, and Done deletes it
  /// once its text is in History.
  @Test func theRecordingBeingMadeIsNotTakenAsUnfinished() async throws {
    let dictation = try await recordingSavedSoFar(StubSpeech())

    dictation.history.takeKeyboardDictations()
    #expect(dictation.history.items == [])
    dictation.stop()
    dictation.history.takeKeyboardDictations()  // nor while it is transcribed
    #expect(dictation.history.items == [])
    try await waitForTheWork(dictation)

    #expect(dictation.history.items.map(\.text) == ["<48000>"])
    #expect(recordings == [])
    dictation.coolDown()
  }

  /// The model fails after Done: the whole recording waits in History, the keyboard is told, and it can be tried again.
  @Test func aDictationTheAppCannotTranscribeWaitsInHistory() async throws {
    let speech = StubSpeech()
    await speech.failDecodes(of: 48_000)
    defaults.set("asked", forKey: DictationChannel.requestIdKey)
    let dictation = try await recordingSavedSoFar(speech)

    dictation.stop()
    try await waitForTheWork(dictation)

    let kept = try #require(dictation.history.items.first)
    #expect(dictation.history.items.count == 1)
    #expect(UnfinishedAudio.read(kept.audio ?? "", in: audio)?.count == 48_000)
    #expect(dictation.resumeErrors[kept.id] != nil)
    #expect(DictationChannel.takeFailure(of: "another", from: defaults) == false)
    #expect(DictationChannel.takeFailure(of: "asked", from: defaults))
    #expect(DictationChannel.takeFailure(of: "asked", from: defaults) == false)  // said once
    dictation.coolDown()
  }

  /// iOS ends the app's background time before the text is ready: the dictation waits in History.
  @Test func runningOutOfBackgroundTimeKeepsTheDictation() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech)
    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()
    await speech.holdTheNextDecode()
    dictation.stop()
    await speech.waitUntilHeld()

    dictation.backgroundTimeRanOut()
    await speech.release()
    try await waitForTheWork(dictation)

    #expect(dictation.history.items.map(\.isUnfinished) == [true])
    await dictation.resumeUnfinished()
    #expect(dictation.history.items.map(\.text) == ["<208800> <192000> <231200>"])
    #expect(recordings == [])
    dictation.coolDown()
  }

  /// Turning off Keep the mic ready mid-dictation ends it as Done does.
  @Test func turningTheMicrophoneOffWhileListeningTypesTheDictation() async throws {
    let mic = StoppedAudio()
    let dictation = try service(StubSpeech(), recorder: mic)
    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()

    dictation.turnOff()
    try await waitForTheWork(dictation)

    #expect(mic.running == false)
    #expect(dictation.state == .needsApp)
    #expect(defaults.string(forKey: DictationChannel.resultKey) == "<208800> <192000> <231200>")
    #expect(dictation.history.items.count == 1)
  }

  /// The iPhone is locked when the text is ready: History cannot be written, so the recording stays until the unlock.
  @Test func textFinishedWhileLockedIsSavedOnUnlock() throws {
    let file = dir.appending(path: "h.json")
    let history = History(file: file, audio: audio)
    let id = UUID()
    let name = try #require(UnfinishedAudio.write([Float](repeating: 0.1, count: 16_000), id: id, language: "en", in: audio))
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)  // the file cannot be written

    #expect(throws: (any Error).self) { try history.add(Dictation(id: id, text: "said while locked", date: Date(), language: "en"), recording: name) }
    #expect(history.items.map(\.text) == ["said while locked"])
    #expect(recordings == [name])

    try FileManager.default.removeItem(at: file)
    history.unlocked()
    #expect(History(file: file).items.map(\.text) == ["said while locked"])
    #expect(recordings == [])
  }

  /// Cancel while the keyboard records types nothing, and what was said waits in History, as with the app recording.
  @Test func cancelWhileTheKeyboardRecordsKeepsTheRecording() async throws {
    let (d, box) = try keyboard(WordsSpeech("hello"))

    d.start()
    d.cancel()

    let kept = KeyboardDictationInbox.read(from: inbox)
    #expect(d.state == .idle)
    #expect(box.texts == [])
    #expect(kept.map(\.isUnfinished) == [true])
    #expect(kept.compactMap(\.audio) == recordings)
    #expect(kept.first.flatMap { UnfinishedAudio.read($0.audio ?? "", in: audio)?.count } == 32_000)
  }

  /// iOS ends the keyboard while it records: History finds what was saved so far.
  @Test func aKeyboardIOSEndsWhileRecordingLeavesItsRecording() async throws {
    let (d, _) = try keyboard(WordsSpeech("hello"), source: RecordingAudio())
    d.start()
    try await waitForASave()

    let history = History(file: dir.appending(path: "h.json"), inbox: inbox, audio: audio)
    history.takeKeyboardDictations()

    #expect(history.items.map(\.isUnfinished) == [true])
    #expect(history.items.first.flatMap { UnfinishedAudio.read($0.audio ?? "", in: audio)?.count } == 32_000)
    d.cancel()
  }

  /// A save that fails is made up for by the next, with nothing missing or twice.
  @Test func aFailedSaveIsTriedAgain() throws {
    let tone = (0..<48_000).map { Float($0 % 100) / 100 }
    let recording = SavedRecording(language: "en", in: audio, every: .zero)
    recording.save(from: RecordingAudio(tone[..<16_000]))
    try setWritable(false)
    recording.save(from: RecordingAudio(tone[..<32_000]))
    #expect(UnfinishedAudio.read(recording.name, in: audio)?.count == 16_000)

    try setWritable(true)
    recording.save(from: RecordingAudio(tone[...]))

    let saved = try #require(UnfinishedAudio.read(recording.name, in: audio))
    #expect(UnfinishedAudio.pcm(saved) == UnfinishedAudio.pcm(tone))
  }

  /// The disk fills up before Done, so only the start of the recording is on it: the dictation is still one entry.
  @Test func aRecordingSavedInPartIsNotASecondDictation() async throws {
    let speech = WordsSpeech("hello", holdLoad: true)
    let (d, box) = try keyboard(speech, source: RecordingAudio())
    d.start()
    try await waitForASave()

    try setWritable(false)
    d.keyboardClosed()
    #expect(recordings.first.flatMap { UnfinishedAudio.read($0, in: audio)?.count } == 32_000)  // of 48,000
    try setWritable(true)
    await speech.releaseLoad()
    try await waitUntilIdle(d)

    let history = History(file: dir.appending(path: "h.json"), inbox: inbox, audio: audio)
    history.takeKeyboardDictations()
    #expect(box.texts == ["hello"])
    #expect(history.items.map(\.text) == ["hello"])
    #expect(recordings == [])
  }

  /// A recording is never in a device backup.
  @Test func recordingsAreLeftOutOfBackups() throws {
    _ = try #require(UnfinishedAudio.write([0.1], id: UUID(), language: "en", in: audio))
    #expect(try audio.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
  }
}
