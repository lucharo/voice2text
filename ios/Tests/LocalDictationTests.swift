import Foundation
import Testing
@testable import V2T
import V2TSpeech

/// A model that hears the same words every time, and can be held in its load or fail it.
actor WordsSpeech: SpeechModel {
  let words: String
  private let loadFails: Bool
  private var holdLoad: Bool
  private var holdDecode = false
  private var gate: CheckedContinuation<Void, Never>?
  private var decodeGate: CheckedContinuation<Void, Never>?
  private(set) var loads = 0
  private(set) var decodes = 0

  init(_ words: String, holdLoad: Bool = false, loadFails: Bool = false) {
    self.words = words
    self.holdLoad = holdLoad
    self.loadFails = loadFails
  }

  func prepare(language: String, allowDownload: Bool, progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws {
    loads += 1
    if holdLoad { await withCheckedContinuation { gate = $0 } }
    if loadFails { throw SpeechEngine.EngineError.notReady }
  }

  func unload() {}

  func transcribe(_ samples: [Float], language: String) async throws -> String {
    decodes += 1
    if holdDecode { holdDecode = false; await withCheckedContinuation { decodeGate = $0 } }
    return words
  }

  func holdTheNextDecode() { holdDecode = true }
  var decodeIsHeld: Bool { decodeGate != nil }
  func releaseDecode() { decodeGate?.resume(); decodeGate = nil }

  var loadIsHeld: Bool { gate != nil }
  func releaseLoad() { holdLoad = false; gate?.resume(); gate = nil }
}

/// The keyboard's microphone, giving its whole recording at Done (nothing while recording, so no piece is decoded
/// early) and counting begins and ends.
final class KeyboardMic: AudioSource, @unchecked Sendable {
  let recording: [Float]
  private(set) var begins = 0, ends = 0
  private(set) var switchedTo: [MicrophoneChoice] = []
  private(set) var choice: MicrophoneChoice = .iPhone
  init(seconds: Double) { recording = [Float](repeating: 0.1, count: Int(seconds * 16_000)) }
  var running: Bool { false }
  func warmUp() throws {}
  func coolDown() {}
  func begin() { begins += 1 }
  func end() -> [Float] { ends += 1; return recording }
  func captured(from offset: Int) -> [Float] { [] }
  func switchMicrophone(to choice: MicrophoneChoice) throws {
    switchedTo.append(choice)
    self.choice = choice
  }
  var level: Float { 0 }
  var microphone: Microphone? { Microphone(name: choice == .connected ? "Test headset" : "Test mic") }
}

/// Dictation inside the keyboard (#243): what it types, what it keeps for History, and that Cancel, a stray tap and a
/// model that fails to load type nothing.
@Suite(.serialized) @MainActor struct LocalDictationTests {
  let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-local-\(UUID().uuidString)")
  var inbox: URL { dir.appending(path: "inbox.jsonl") }
  /// One suite for the class, emptied per test: the loader's marks never reach the App Group's real defaults.
  let defaults: UserDefaults = {
    let d = UserDefaults(suiteName: "v2t-local-dictation-tests")!
    d.removePersistentDomain(forName: "v2t-local-dictation-tests")
    return d
  }()

  func dictation(_ speech: WordsSpeech, mic: KeyboardMic, dictionary: String = "") throws -> (LocalDictation, Box) {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let words = PersonalDictionary(file: dir.appending(path: "dictionary.txt"))
    try words.save(PersonalDictionary.header + dictionary)
    let d = LocalDictation(source: mic, speech: SpeechLoader(model: speech, language: { "en" }, defaults: defaults), dictionary: words,
                           cleaner: { nil }, inbox: inbox, audio: dir.appending(path: "audio"), language: { "en" },
                           microphoneChoice: { .iPhone })
    let box = Box()
    d.onText = { box.texts.append($0) }
    d.onError = { box.errors.append($0) }
    return (d, box)
  }

  final class Box { var texts: [String] = []; var errors: [String] = [] }

  func waitUntilIdle(_ d: LocalDictation) async throws {
    let deadline = Date().addingTimeInterval(10)
    while d.state != .idle, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(d.state == .idle)
  }

  @Test func doneTypesTheWordsWithTheDictionaryAppliedAndKeepsThemForHistory() async throws {
    let mic = KeyboardMic(seconds: 2)
    let (d, box) = try dictation(WordsSpeech("testing on the simulator"), mic: mic, dictionary: "simulator => iPhone Simulator\n")

    d.start()
    let listening = d.state
    d.stop()
    let transcribing = d.state
    try await waitUntilIdle(d)

    #expect([listening, transcribing] == [.listening, .transcribing])
    #expect(box.texts == ["testing on the iPhone Simulator"])
    #expect(box.errors == [])
    #expect(mic.begins == 1)
    #expect(mic.ends == 1)
    let kept = KeyboardDictationInbox.read(from: inbox)
    #expect(kept.map(\.text) == ["testing on the iPhone Simulator"])
    #expect(kept.map(\.heard) == ["testing on the simulator"])
    #expect(kept.first?.timings?.audio == 2)
    #expect(d.takeReport()?.audio == 2)
  }

  /// Switching microphones mid-recording on the in-keyboard recorder updates the source without stopping (#248).
  @Test func switchMicrophoneWhileListeningUpdatesSourceAndKeepsRecording() async throws {
    let mic = KeyboardMic(seconds: 2)
    let (d, box) = try dictation(WordsSpeech("after switching mics"), mic: mic)

    d.start()
    #expect(d.microphone == Microphone(name: "Test mic"))
    // Reselecting the current microphone does not restart capture (roborev #19565).
    d.switchMicrophone(to: .iPhone)
    #expect(mic.switchedTo == [])
    d.switchMicrophone(to: .connected)
    #expect(d.state == .listening)
    #expect(mic.switchedTo == [.connected])
    #expect(d.microphone == Microphone(name: "Test headset"))
    d.switchMicrophone(to: .connected)
    #expect(mic.switchedTo == [.connected])
    d.stop()
    try await waitUntilIdle(d)
    #expect(box.texts == ["after switching mics"])
  }

  @Test func aDictationThatEndsWhileTheModelLoadsWaitsForItThenTypes() async throws {
    let speech = WordsSpeech("hello there", holdLoad: true)
    let (d, box) = try dictation(speech, mic: KeyboardMic(seconds: 1))

    d.start()  // starts the load, which stays held
    d.stop()
    let deadline = Date().addingTimeInterval(5)
    while !(await speech.loadIsHeld), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(300))  // past the tail: transcribing, waiting on the load
    let waiting = (d.state, box.texts)
    #expect(d.progress?.label(at: Date().addingTimeInterval(2)) == "Loading model…")
    await speech.holdTheNextDecode()
    await speech.releaseLoad()
    while !(await speech.decodeIsHeld), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(d.progress?.label(at: Date()) == "Transcribing…")
    await speech.releaseDecode()
    try await waitUntilIdle(d)
    #expect(d.progress == nil)

    #expect(waiting.0 == .transcribing)
    #expect(waiting.1 == [])
    #expect(box.texts == ["hello there"])
    #expect(await speech.loads == 1)
  }

  @Test func cancelWhileTheModelLoadsTypesAndKeepsNothing() async throws {
    let speech = WordsSpeech("hello there", holdLoad: true)
    let (d, box) = try dictation(speech, mic: KeyboardMic(seconds: 1))

    d.start()
    d.stop()
    try await Task.sleep(for: .milliseconds(300))
    d.cancel()
    let afterCancel = d.state
    #expect(d.progress == nil)
    await speech.releaseLoad()
    try await Task.sleep(for: .milliseconds(300))

    #expect(afterCancel == .idle)
    #expect(box.texts == [])
    #expect(await speech.decodes == 0)
    #expect(KeyboardDictationInbox.read(from: inbox) == [])
  }

  @Test func cancelWhileListeningEndsTheRecordingAndTypesNothing() async throws {
    let mic = KeyboardMic(seconds: 1)
    let (d, box) = try dictation(WordsSpeech("hello"), mic: mic)

    d.start()
    d.cancel()
    try await Task.sleep(for: .milliseconds(300))

    #expect(d.state == .idle)
    #expect(mic.ends == 1)  // what it recorded waits in History: UnfinishedDictationTests
    #expect(box.texts == [])
  }

  /// Done, then Cancel and a new dictation within Done's tail: the cancelled one never ends the new recording.
  @Test func aDictationCancelledInDonesTailLeavesTheNextRecordingAlone() async throws {
    let mic = KeyboardMic(seconds: 1)
    let speech = WordsSpeech("hello")
    let (d, box) = try dictation(speech, mic: mic)

    d.start()
    d.stop()
    d.cancel()  // inside the 150 ms tail
    d.start()
    try await Task.sleep(for: .milliseconds(400))

    #expect(d.state == .listening)
    #expect(mic.begins == 2)
    #expect(mic.ends == 1)  // the cancelled recording's, by cancel
    #expect(box.texts == [])
    #expect(await speech.decodes == 0)
    d.cancel()
  }

  /// Cancel while a long recording's first piece is in the model: its other pieces are never decoded.
  @Test func cancelWhileALongRecordingDecodesStopsItsOtherPieces() async throws {
    let speech = WordsSpeech("hello")
    let (d, box) = try dictation(speech, mic: KeyboardMic(seconds: 40))  // three pieces, all decoded after Done
    await speech.holdTheNextDecode()

    d.start()
    d.stop()
    let deadline = Date().addingTimeInterval(5)
    while !(await speech.decodeIsHeld), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    d.cancel()
    try await Task.sleep(for: .milliseconds(50))  // the abandon reaches the transcriber's actor, as in DictationEndTests
    await speech.releaseDecode()
    try await Task.sleep(for: .milliseconds(400))

    #expect(await speech.decodes == 1)
    #expect(box.texts == [])
  }

  /// A model that failed to load in this keyboard: the next mic tap records nothing (the app takes it instead).
  @Test func afterAFailedLoadNothingMoreIsRecorded() async throws {
    let mic = KeyboardMic(seconds: 1)
    let (d, _) = try dictation(WordsSpeech("hello", loadFails: true), mic: mic)
    d.start()
    d.stop()
    try await waitUntilIdle(d)

    d.start()

    #expect(d.canRecord == false)
    #expect(d.state == .idle)
    #expect(mic.begins == 1)
  }

  /// The keyboard loads whichever model is picked in the app if a keyboard has the memory for it. Parakeet needs far
  /// more; with it, or before the app has said which, dictation goes through the app.
  @Test(arguments: [("nemotron", SpeechEngine.Model.nemotron), ("cohereNano", .cohereNano), ("parakeet", nil), ("newer", nil), (nil, nil)]
    as [(String?, SpeechEngine.Model?)])
  func theKeyboardLoadsTheModelPickedInTheApp(saved: String?, expected: SpeechEngine.Model?) {
    defaults.set(saved, forKey: DictationChannel.speechModelKey)

    #expect(SpeechLoader.picked(defaults: defaults) == expected)
  }

  /// A model loads only with its own memory free and some to spare; 0 is a process without a limit.
  @Test func aModelLoadsOnlyWhereItsMemoryIsFree() {
    let needed = SpeechEngine.Model.cohereNano.memoryMB + SpeechLoader.spareMB

    #expect([needed, needed - 1, 0].map { SpeechLoader.hasRoom(for: .cohereNano, availableMB: $0) } == [true, false, true])
  }

  /// After another model is picked, the keyboard lets go of the one it holds, but only once that one's reads are over.
  @Test func aModelNoLongerPickedIsKeptUntilItsReadsEnd() async throws {
    let speech = WordsSpeech("hello", holdLoad: true)
    let loader = SpeechLoader(model: speech, speech: .nemotron, language: { "en" }, defaults: defaults)

    loader.preload()
    let deadline = Date().addingTimeInterval(5)
    while !(await speech.loadIsHeld), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    let duringLoad = loader.serves(.cohereNano)
    await speech.releaseLoad()
    try await loader.ready()

    #expect(duringLoad)
    #expect(loader.serves(.cohereNano) == false)
    #expect(loader.serves(.nemotron))
  }

  @Test func onlyASuccessfulKeyboardLoadStartsTidyingAndOnlyOnce() async throws {
    var starts = 0
    let failure = SpeechLoader(model: WordsSpeech("", loadFails: true), language: { "en" }, defaults: defaults)
    failure.preload { starts += 1 }
    await #expect(throws: SpeechEngine.EngineError.self) { try await failure.ready() }
    #expect(starts == 0)

    let success = SpeechLoader(model: WordsSpeech(""), language: { "en" }, defaults: defaults)
    success.preload { starts += 1 }
    try await success.ready()
    success.preload { starts += 1 }
    try await success.ready()
    #expect(starts == 1)
  }

  /// While the keyboard loads the model it marks it, so the app's Delete waits; the mark goes when the load ends.
  @Test func theLoadIsMarkedWhileItRuns() async throws {
    let speech = WordsSpeech("hello", holdLoad: true)
    let loader = SpeechLoader(model: speech, language: { "en" }, defaults: defaults)

    loader.preload()
    let deadline = Date().addingTimeInterval(5)
    while !(await speech.loadIsHeld), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    let duringLoad = DictationChannel.keyboardIsLoading(defaults)
    await speech.releaseLoad()
    try await loader.ready()

    #expect(duringLoad)
    #expect(DictationChannel.keyboardIsLoading(defaults) == false)
  }

  /// The mark also covers a dictation's transcription (it may reload the model for a new language), and stays while
  /// a load still runs after it.
  @Test func theMarkCoversATranscriptionAndOutlastsItForALoad() async throws {
    let speech = WordsSpeech("hello", holdLoad: true)
    let (d, _) = try dictation(speech, mic: KeyboardMic(seconds: 1))
    await speech.holdTheNextDecode()

    d.start()  // starts the held load: marked
    let deadline = Date().addingTimeInterval(5)
    while !(await speech.loadIsHeld), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    await speech.releaseLoad()
    d.stop()
    while !(await speech.decodeIsHeld), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    let duringDecode = DictationChannel.keyboardIsLoading(defaults)
    await speech.releaseDecode()
    try await waitUntilIdle(d)

    #expect(duringDecode)
    #expect(DictationChannel.keyboardIsLoading(defaults) == false)
  }

  /// The mark holds for the whole recording too (a long one decodes pieces, which may reload the model), not only
  /// while the model loads, and goes with Cancel.
  @Test func theMarkHoldsWhileRecordingAndGoesWithCancel() async throws {
    let speech = WordsSpeech("hello")
    let (d, _) = try dictation(speech, mic: KeyboardMic(seconds: 1))

    d.start()
    let deadline = Date().addingTimeInterval(5)
    while await speech.loads == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(100))  // the load is over: only the recording's hold is left
    let whileRecording = DictationChannel.keyboardIsLoading(defaults)
    d.cancel()

    #expect(whileRecording)
    #expect(DictationChannel.keyboardIsLoading(defaults) == false)
  }

  /// A hold longer than the mark's timeout keeps it fresh (written again on a timer), and stops refreshing once it ends.
  @Test func aLongHoldKeepsTheMarkFresh() async throws {
    let loader = SpeechLoader(model: WordsSpeech("hello"), language: { "en" }, defaults: defaults, markRefresh: 0.1)

    loader.beginReading()
    let first = defaults.double(forKey: DictationChannel.keyboardLoadingKey)
    try await Task.sleep(for: .milliseconds(350))
    let later = defaults.double(forKey: DictationChannel.keyboardLoadingKey)
    loader.endReading()
    try await Task.sleep(for: .milliseconds(250))

    #expect(later > first)
    #expect(defaults.object(forKey: DictationChannel.keyboardLoadingKey) == nil)  // no refresh after the end
  }

  /// The app marks the model missing as it starts deleting it: the keyboard loads nothing from those files.
  @Test func noLoadStartsWhileTheAppDeletesTheModel() async throws {
    defaults.set(true, forKey: DictationChannel.modelMissingKey)
    let speech = WordsSpeech("hello")
    let loader = SpeechLoader(model: speech, language: { "en" }, defaults: defaults)

    loader.preload()
    await #expect(throws: (any Error).self) { try await loader.ready() }

    #expect(loader.failed)
    #expect(await speech.loads == 0)
  }

  /// Held over a second while the microphone gave nothing (WebKit starting late): nothing to type, and the user is
  /// told instead of seeing nothing happen. A quick tap stays silent (aStrayTapTypesNothing).
  @Test func aRecordingTheMicrophoneMissedSaysSo() async throws {
    let (d, box) = try dictation(WordsSpeech("hello"), mic: KeyboardMic(seconds: 0))

    d.start()
    try await Task.sleep(for: .milliseconds(1100))
    d.stop()
    try await waitUntilIdle(d)

    #expect(box.texts == [])
    #expect(box.errors == [LocalDictation.noAudioMessage])
  }

  @Test func aStrayTapTypesNothing() async throws {
    let speech = WordsSpeech("hello")
    let (d, box) = try dictation(speech, mic: KeyboardMic(seconds: 0.2))

    d.start()
    d.stop()
    try await waitUntilIdle(d)

    #expect(box.texts == [])
    #expect(box.errors == [])
    #expect(await speech.decodes == 0)
    #expect(d.takeReport()?.typed == false)
  }

  /// Silence: the model hears nothing, nothing is typed or kept, and the report says so (with the recording's peak).
  @Test func silenceTypesNothingAndTheReportSaysSo() async throws {
    let (d, box) = try dictation(WordsSpeech(""), mic: KeyboardMic(seconds: 1))

    d.start()
    d.stop()
    try await waitUntilIdle(d)

    #expect(box.texts == [])
    #expect(KeyboardDictationInbox.read(from: inbox) == [])
    let report = d.takeReport()
    #expect(report?.typed == false)
    #expect(report?.peak == 0.1)
  }

  /// The recording is not lost with the model (#273): it waits in History, unfinished, for the app to transcribe.
  @Test func aModelThatFailsToLoadSaysSoAndTypesNothing() async throws {
    let (d, box) = try dictation(WordsSpeech("hello", loadFails: true), mic: KeyboardMic(seconds: 1))

    d.start()
    d.stop()
    try await waitUntilIdle(d)

    #expect(box.texts == [])
    #expect(box.errors == [LocalDictation.keptMessage])
    #expect(KeyboardDictationInbox.read(from: inbox).map(\.isUnfinished) == [true])
  }
}
