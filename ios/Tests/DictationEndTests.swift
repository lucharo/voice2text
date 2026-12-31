import Foundation
import Testing
import UIKit
@testable import V2T
import V2TSpeech

/// A speech model that loads at once and names each decode by its length; the next load or decode can be held
/// until `release()`, standing in for a slow compile or a decode that never ends.
actor StubSpeech: SpeechModel {
  private(set) var decodes: [Int] = []
  private var holdLoad = false
  private var failLoad = false
  func failTheLoad() { failLoad = true }
  private var holdDecode = false
  private var gate: CheckedContinuation<Void, Never>?
  private var started: CheckedContinuation<Void, Never>?

  func prepare(language: String, allowDownload: Bool, progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws {
    if holdLoad { holdLoad = false; await hold() }
    if failLoad { throw StubFailure() }
  }

  func unload() {}

  func transcribe(_ samples: [Float], language: String) async throws -> String {
    decodes.append(samples.count)
    if failing.contains(samples.count) { throw StubFailure() }
    if holdDecode { holdDecode = false; await hold() }
    return "<\(samples.count)>"
  }

  private var failing: Set<Int> = []
  struct StubFailure: Error {}
  /// Every decode of exactly `count` samples throws.
  func failDecodes(of count: Int) { failing.insert(count) }
  func holdTheNextLoad() { holdLoad = true }
  func holdTheNextDecode() { holdDecode = true }
  /// Returns once the held load or decode has started.
  var isHeld: Bool { gate != nil }
  func waitUntilHeld() async {
    if gate != nil { return }
    await withCheckedContinuation { started = $0 }
  }
  func release() { gate?.resume(); gate = nil }

  private func hold() async {
    await withCheckedContinuation {
      gate = $0
      started?.resume()
      started = nil
    }
  }
}

/// A microphone whose whole recording arrives at Stop (nothing while recording), so every piece is decoded then.
final class StoppedAudio: AudioSource, @unchecked Sendable {
  let samples: [Float]

  /// 13 s of speech, a pause, 11.5 s, a pause, 14 s: three pieces at Stop, the first 208,800 samples.
  init(samples: [Float]? = nil) {
    self.samples = samples ?? {
      func speech(_ s: Double) -> [Float] { (0..<Int(s * 16_000)).map { $0 % 2 == 0 ? 0.5 : -0.5 } }
      let pause = [Float](repeating: 0, count: 8_000)
      return speech(13) + pause + speech(11.5) + pause + speech(14)
    }()
  }
  private(set) var running = false
  func warmUp() throws { running = true }
  func coolDown() { running = false }
  func begin() {}
  func end() -> [Float] { samples }
  func captured(from offset: Int) -> [Float] { [] }
  var level: Float { 0 }
  var microphone: Microphone? { nil }
}

/// A microphone that has given `heard` so far, and the rest at Stop.
final class RecordingAudio: AudioSource, @unchecked Sendable {
  let heard: [Float], rest: [Float]
  init(heard: Int = 32_000, rest: Int = 16_000) {
    self.heard = [Float](repeating: 0.5, count: heard)
    self.rest = [Float](repeating: -0.5, count: rest)
  }
  init(_ heard: ArraySlice<Float>) { (self.heard, rest) = (Array(heard), []) }
  private(set) var running = false
  func warmUp() throws { running = true }
  func coolDown() { running = false }
  func begin() {}
  func end() -> [Float] { heard + rest }
  func captured(from offset: Int) -> [Float] { Array(heard.dropFirst(offset)) }
  var level: Float { 0 }
  var microphone: Microphone? { nil }
}

/// The clock the service reads, moved on by the test.
final class TestClock: @unchecked Sendable {
  var now = Date(timeIntervalSince1970: 1_800_000_000)
}

/// A dictation can always be ended: Cancel after Done, or the session ending, stops the transcription, and nothing it
/// produces afterwards is typed. Cancelled, nothing is kept; ended any other way, its recording waits in History.
@MainActor struct DictationEndTests {
  let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-end-\(UUID().uuidString)")
  let defaults = UserDefaults(suiteName: "v2t-end-\(UUID().uuidString)")!
  let clock = TestClock()

  /// A service with its model "on the device" (a temporary folder), no cleanup, and `speech` as the model.
  func service(_ speech: StubSpeech, loadedBefore: Bool = false, recorder: AudioSource = StoppedAudio(),
               recommendation: Recommendation = .choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false)),
               makeCleaner: @escaping (Recommendation.Cleanup) -> Cleaner = { Cleaner(kind: $0) }) throws -> DictationService {
    let model = dir.appending(path: "Models/model")
    try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 1_000).write(to: model.appending(path: "vocab.json"))
    let store = ModelStore(modelFolder: model, folders: [dir.appending(path: "Models")]) { ModelStore.hasAll(["vocab.json"], in: $0) }
    if loadedBefore { store.markLoaded() }
    let dictation = DictationService(
      recommendation: recommendation, history: History(file: dir.appending(path: "h.json"), audio: dir.appending(path: "audio")),
      dictionary: PersonalDictionary(file: dir.appending(path: "d.txt")), recorder: recorder, store: store,
      engine: speech, defaults: defaults, now: { [clock] in clock.now }, makeCleaner: makeCleaner)
    dictation.refreshModelStorage()
    return dictation
  }

  /// Ready, warm, and stopped with the first piece held in the model.
  func transcribingWithTheFirstPieceHeld(_ speech: StubSpeech) async throws -> DictationService {
    let dictation = try service(speech)
    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()
    await speech.holdTheNextDecode()
    dictation.stop()
    await speech.waitUntilHeld()
    return dictation
  }

  /// Lets the cancelled piece finish in the model, then waits for the stopped dictation's work to end.
  func releaseAndWaitForTheWork(_ dictation: DictationService, _ speech: StubSpeech) async throws {
    try await Task.sleep(for: .milliseconds(50))  // the abandon reaches the transcriber's actor
    await speech.release()
    let deadline = Date().addingTimeInterval(10)
    while dictation.pendingTranscriptions > 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
  }

  func expectNothingDelivered(_ dictation: DictationService) {
    #expect(defaults.string(forKey: DictationChannel.resultKey) == nil)
    #expect(dictation.history.items.isEmpty)
    #expect(dictation.lastText == "")
  }

  var recordings: [String] { (try? FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "audio").path)) ?? [] }

  /// Nothing typed, and `count` dictations waiting in History with their recordings.
  func expectKeptUnfinished(_ dictation: DictationService, count: Int = 1) {
    #expect(defaults.string(forKey: DictationChannel.resultKey) == nil)
    #expect(dictation.history.items.map(\.isUnfinished) == Array(repeating: true, count: count))
    #expect(Set(recordings) == Set(dictation.history.items.compactMap(\.audio)))
  }

  /// Another app or a web page opening v2t://dictate does not start a recording; the keyboard, which names the
  /// request it wrote, does.
  @Test func onlyTheKeyboardsLinkStartsARecording() async throws {
    let dictation = try service(StubSpeech())
    await dictation.prepareModel()
    defaults.set("asked", forKey: DictationChannel.requestIdKey)

    for link in ["v2t://dictate", "v2t://dictate?request=", "v2t://dictate?request=guessed", "v2t://notes?request=asked"] {
      dictation.opened(URL(string: link)!)
      #expect(dictation.state != .listening, "\(link)")
      #expect(!dictation.cameFromKeyboard, "\(link)")
    }
    dictation.opened(DictationChannel.url(request: "asked"))

    #expect(dictation.state == .listening)
    dictation.coolDown()
  }

  /// With the mic ready, another app posting the start notification records nothing; the keyboard's request records once.
  @Test func onlyTheKeyboardsStartRecords() async throws {
    let dictation = try service(StubSpeech())
    await dictation.prepareModel()
    dictation.warmUp()
    defaults.set("asked", forKey: DictationChannel.requestIdKey)

    dictation.keyboardAskedToStart()
    #expect(dictation.state == .idle)
    defaults.set("stale", forKey: DictationChannel.startAskedKey)
    dictation.keyboardAskedToStart()
    #expect(dictation.state == .idle)

    DictationChannel.askToStart(in: defaults)
    dictation.keyboardAskedToStart()
    #expect(dictation.state == .listening)
    dictation.stop()
    dictation.keyboardAskedToStart()  // the same notification again
    #expect(dictation.state != .listening)
    dictation.coolDown()
  }

  /// #280: a keyboard that reopens mid-dictation (after a lock or an app switch) times the recording from when the
  /// app began it, which the app writes as it starts listening.
  @Test func startingARecordingWritesWhenItBegan() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech)
    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()
    #expect(dictation.state == .listening)
    #expect(defaults.double(forKey: DictationChannel.listeningSinceKey) == clock.now.timeIntervalSince1970)
    dictation.coolDown()
  }

  @Test func cancelAfterDoneFreesTheKeyboardStopsDecodingAndDeliversNothing() async throws {
    let speech = StubSpeech()
    let dictation = try await transcribingWithTheFirstPieceHeld(speech)

    dictation.cancelTranscription()
    let stateAtCancel = dictation.state
    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(stateAtCancel == .idle)
    #expect(await speech.decodes == [208_800])  // the two pieces after the held one are never decoded
    #expect(dictation.pendingTranscriptions == 0)
    expectNothingDelivered(dictation)
    dictation.coolDown()
  }

  @Test func theSessionEndingWhileTranscribingStopsDecodingAndKeepsTheRecording() async throws {
    let speech = StubSpeech()
    let dictation = try await transcribingWithTheFirstPieceHeld(speech)

    dictation.coolDown()
    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(dictation.state == .needsApp)
    #expect(await speech.decodes == [208_800])
    expectKeptUnfinished(dictation)
  }

  @Test func aReloadKeepsTheOldWireStateAndStartsTheClockOnlyAtDecode() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech, loadedBefore: true)
    let version = SpeechLoadVersion(model: dictation.speech.rawValue)
    #expect(!version.afterUpdate(in: defaults))  // unknown is not an update
    defaults.set("earlier build", forKey: version.key)
    defaults.set("one", forKey: DictationChannel.requestIdKey)
    await speech.holdTheNextLoad()
    await speech.holdTheNextDecode()
    let preparation = Task { await dictation.prepareModel() }
    await speech.waitUntilHeld()
    dictation.warmUp()
    dictation.start()
    dictation.stop()
    let loading = DictationProgress.loading(since: clock.now, afterUpdate: true)
    #expect(dictation.progress == loading)
    #expect(defaults.string(forKey: DictationChannel.stateKey) == "transcribing")
    #expect(DictationProgress.read(request: "one", from: defaults) == loading)
    #expect(DictationProgress.read(request: "two", from: defaults) == nil)
    clock.now.addTimeInterval(8)
    await speech.release()
    await preparation.value
    let deadline = Date().addingTimeInterval(5)
    while !(await speech.isHeld), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(await speech.decodes.count == 1)
    #expect(DictationProgress.read(request: "one", from: defaults) == .transcribing(since: clock.now))
    #expect(!version.afterUpdate(in: defaults))
    try await releaseAndWaitForTheWork(dictation, speech)
    #expect(DictationProgress.read(request: "one", from: defaults) == nil)
    dictation.coolDown()
  }

  @Test func failedLoadKeepsTheRecordingAndDoesNotMarkTheBuildLoaded() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech, loadedBefore: true)
    let version = SpeechLoadVersion(model: dictation.speech.rawValue)
    defaults.set("earlier build", forKey: version.key)
    await speech.failTheLoad()
    dictation.warmUp()
    dictation.start()
    dictation.stop()
    try await releaseAndWaitForTheWork(dictation, speech)
    #expect(version.afterUpdate(in: defaults))
    #expect(dictation.progress == nil)
    #expect(await speech.decodes.isEmpty)
    expectKeptUnfinished(dictation)
    dictation.coolDown()
  }

  @Test func expiredLoadCannotOverwriteTheNextRecording() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech, loadedBefore: true)
    await speech.holdTheNextLoad()
    dictation.warmUp()
    dictation.start()
    dictation.stop()
    await speech.waitUntilHeld()
    clock.now = try #require(dictation.warmUntil).addingTimeInterval(1)
    dictation.beat()
    #expect(dictation.progress == nil)
    #expect(dictation.state == .needsApp)
    dictation.warmUp()
    dictation.start()
    try await releaseAndWaitForTheWork(dictation, speech)
    #expect(dictation.state == .listening)
    #expect(dictation.progress == nil)
    #expect(await speech.decodes.isEmpty)
    dictation.coolDown()
  }

  /// Cancel while the dictation waits for the model to load: once it loads, nothing is decoded.
  @Test func cancelWhileTheModelLoadsDecodesNothing() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech, loadedBefore: true)
    dictation.warmUp()
    dictation.start()
    await speech.holdTheNextLoad()
    dictation.stop()
    await speech.waitUntilHeld()

    #expect(dictation.progress == .loading(since: clock.now, afterUpdate: false))
    dictation.cancelTranscription()
    #expect(dictation.progress == nil)
    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(dictation.state == .idle)
    #expect(await speech.decodes == [])
    expectNothingDelivered(dictation)
    dictation.coolDown()
  }

  @Test func aTranscriptionWithinTheSessionTimeKeepsTheSessionOn() async throws {
    let speech = StubSpeech()
    let dictation = try await transcribingWithTheFirstPieceHeld(speech)
    let until = try #require(dictation.warmUntil)

    clock.now = until.addingTimeInterval(-1)
    dictation.beat()

    #expect(dictation.state == .transcribing)
    dictation.coolDown()
    try await releaseAndWaitForTheWork(dictation, speech)
  }

  /// A transcription still running when the user's warm time since Done runs out ends with the session, so a
  /// stuck decode cannot keep the microphone on for ever.
  @Test func theSessionExpiringEndsATranscriptionStillRunning() async throws {
    let speech = StubSpeech()
    let dictation = try await transcribingWithTheFirstPieceHeld(speech)
    let until = try #require(dictation.warmUntil)

    clock.now = until.addingTimeInterval(1)
    dictation.beat()
    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(dictation.state == .needsApp)
    #expect(dictation.warmUntil == nil)
    #expect(await speech.decodes == [208_800])
    expectKeptUnfinished(dictation)
  }

  /// Positive control for the stubs: left alone, the same dictation is transcribed and typed.
  @Test func anUncancelledDictationIsDelivered() async throws {
    let speech = StubSpeech()
    let dictation = try await transcribingWithTheFirstPieceHeld(speech)

    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(await speech.decodes == [208_800, 192_000, 231_200])
    #expect(defaults.string(forKey: DictationChannel.resultKey) == "<208800> <192000> <231200>")
    #expect(dictation.history.items.count == 1)
    #expect(dictation.state == .idle)
    dictation.coolDown()
  }

  /// With "Stop after each recording" (-1), Stop turns off the microphone right away while still transcribing and
  /// delivering the text, then stops the heartbeat.
  @Test func stopAfterEachRecordingFreesTheMicrophoneAtStop() async throws {
    defaults.set(-1, forKey: "warmMinutes")
    let speech = StubSpeech()
    let audio = StoppedAudio()
    let dictation = try service(speech, recorder: audio)
    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()
    #expect(audio.running)
    await speech.holdTheNextDecode()
    dictation.stop()
    await speech.waitUntilHeld()
    #expect(audio.running == false)
    #expect(dictation.state == .transcribing)

    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(dictation.state == .needsApp)
    #expect(defaults.double(forKey: DictationChannel.heartbeatKey) == 0)
    #expect(defaults.string(forKey: DictationChannel.resultKey) == "<208800> <192000> <231200>")
  }

  /// iOS taking the microphone after Done (a call, AirPods connecting) frees it, but the stopped dictation still
  /// transcribes from the samples it has and is typed.
  @Test func losingTheMicrophoneAfterDoneStillDeliversTheText() async throws {
    let speech = StubSpeech()
    let audio = StoppedAudio()
    let dictation = try service(speech, recorder: audio)
    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()
    await speech.holdTheNextDecode()
    dictation.stop()
    await speech.waitUntilHeld()

    dictation.audioLost()
    #expect(audio.running == false)
    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(defaults.string(forKey: DictationChannel.resultKey) == "<208800> <192000> <231200>")
    #expect(dictation.state == .needsApp)
    #expect(defaults.double(forKey: DictationChannel.heartbeatKey) == 0)
  }

  /// Losing the microphone with no dictation under way ends the session.
  @Test func losingTheMicrophoneWhileIdleEndsTheSession() async throws {
    let audio = StoppedAudio()
    let dictation = try service(StubSpeech(), recorder: audio)
    await dictation.prepareModel()
    dictation.warmUp()

    dictation.audioLost()

    #expect(audio.running == false)
    #expect(dictation.state == .needsApp)
  }

  /// "Stop after each recording" with the mic turned on and never used still turns off, after five minutes.
  @Test func stopAfterEachRecordingTurnsAnUnusedSessionOff() async throws {
    defaults.set(-1, forKey: "warmMinutes")
    let audio = StoppedAudio()
    let dictation = try service(StubSpeech(), recorder: audio)
    await dictation.prepareModel()
    let on = clock.now
    dictation.warmUp()

    clock.now = on.addingTimeInterval(4 * 60)
    dictation.beat()
    #expect(dictation.state == .idle)
    clock.now = on.addingTimeInterval(5 * 60 + 1)
    dictation.beat()
    #expect(dictation.state == .needsApp)
    #expect(audio.running == false)
  }

  /// Cancelling after Done with "Stop after each recording" frees the mic, stops the heartbeat and delivers nothing.
  @Test func cancelAfterDoneWithStopAfterEachRecordingStopsHeartbeat() async throws {
    defaults.set(-1, forKey: "warmMinutes")
    let speech = StubSpeech()
    let audio = StoppedAudio()
    let dictation = try service(speech, recorder: audio)
    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()
    await speech.holdTheNextDecode()
    dictation.stop()
    await speech.waitUntilHeld()

    dictation.cancelTranscription()
    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(audio.running == false)
    #expect(dictation.state == .needsApp)
    #expect(defaults.double(forKey: DictationChannel.heartbeatKey) == 0)
    expectNothingDelivered(dictation)
  }

  /// Stops a recording as the keyboard's Cancel does: the request moves on first, so its text is never typed (#378).
  func cancelWhileRecording(_ dictation: DictationService, _ speech: StubSpeech) async {
    defaults.set("dictated", forKey: DictationChannel.requestIdKey)
    dictation.start()
    await speech.holdTheNextDecode()
    defaults.set("cancelled", forKey: DictationChannel.requestIdKey)
    dictation.stop()
    await speech.waitUntilHeld()
  }

  /// #378: Cancel while recording frees the keyboard at once. The cancelled dictation is still transcribed and kept
  /// in History, but the mic key can start the next one meanwhile, and the cancelled one ending leaves it alone.
  @Test func cancelWhileRecordingFreesTheKeyboardAtOnceAndKeepsTheDictationInHistory() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech)
    await dictation.prepareModel()
    dictation.warmUp()
    await cancelWhileRecording(dictation, speech)

    #expect(dictation.state == .idle)
    #expect(defaults.string(forKey: DictationChannel.stateKey) == DictationState.idle.rawValue)
    defaults.set("next", forKey: DictationChannel.requestIdKey)
    dictation.start()
    #expect(dictation.state == .listening)

    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(dictation.state == .listening)
    #expect(defaults.string(forKey: DictationChannel.resultKey) == nil)
    #expect(dictation.history.items.map(\.text) == ["<208800> <192000> <231200>"])
    dictation.coolDown()
  }

  /// With "Stop after each recording", Cancel while recording turns the microphone off at once and says so, and the
  /// cancelled dictation still ends in History.
  @Test func cancelWhileRecordingWithStopAfterEachRecordingEndsTheSession() async throws {
    defaults.set(-1, forKey: "warmMinutes")
    let speech = StubSpeech()
    let audio = StoppedAudio()
    let dictation = try service(speech, recorder: audio)
    await dictation.prepareModel()
    dictation.warmUp()
    await cancelWhileRecording(dictation, speech)

    #expect(audio.running == false)
    #expect(dictation.state == .needsApp)

    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(dictation.state == .needsApp)
    #expect(defaults.double(forKey: DictationChannel.heartbeatKey) == 0)
    // its text answers the cancelled request, which the keyboard never types
    #expect(defaults.string(forKey: DictationChannel.resultIdKey) == "dictated")
    #expect(defaults.string(forKey: DictationChannel.requestIdKey) == "cancelled")
    #expect(dictation.history.items.count == 1)
  }

  /// iOS taking the microphone while a dictation cancelled mid-recording is still transcribed frees it and ends the
  /// session, but the dictation is still kept in History (#378).
  @Test func losingTheMicrophoneAfterCancelWhileRecordingStillKeepsTheDictation() async throws {
    let speech = StubSpeech()
    let audio = StoppedAudio()
    let dictation = try service(speech, recorder: audio)
    await dictation.prepareModel()
    dictation.warmUp()
    await cancelWhileRecording(dictation, speech)

    dictation.audioLost()
    #expect(audio.running == false)
    #expect(dictation.state == .needsApp)
    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(dictation.state == .needsApp)
    #expect(defaults.double(forKey: DictationChannel.heartbeatKey) == 0)
    #expect(dictation.history.items.count == 1)
  }

  /// The session ending stops every dictation still transcribing: one cancelled while recording too, after a
  /// newer one has stopped (#378).
  @Test func theSessionEndingStopsADictationCancelledBeforeTheLatest() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech)
    await dictation.prepareModel()
    dictation.warmUp()
    await cancelWhileRecording(dictation, speech)
    defaults.set("next", forKey: DictationChannel.requestIdKey)
    dictation.start()
    dictation.stop()

    dictation.coolDown()
    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(await speech.decodes == [208_800])  // the cancelled one's other pieces, and the latest, never decode
    #expect(dictation.pendingTranscriptions == 0)
    expectKeptUnfinished(dictation, count: 2)
  }

  /// A dictation cancelled while recording keeps its place when a newer one is cancelled after Done and iOS then
  /// takes the microphone: it is still transcribed into History, and the app keeps its background time until then.
  @Test func aDictationCancelledWhileRecordingOutlivesANewerCancelAndALostMicrophone() async throws {
    let speech = StubSpeech()
    let dictation = try service(speech)
    await dictation.prepareModel()
    dictation.warmUp()
    await cancelWhileRecording(dictation, speech)
    defaults.set("next", forKey: DictationChannel.requestIdKey)
    dictation.start()
    dictation.stop()
    dictation.cancelTranscription()  // Cancel after Done, on the newer one

    dictation.audioLost()
    let deadline = Date().addingTimeInterval(5)
    while dictation.pendingTranscriptions > 1, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(dictation.pendingTranscriptions == 1)  // the newer one has ended; the cancelled one is still in the model
    #expect(dictation.backgroundTask != .invalid)
    try await releaseAndWaitForTheWork(dictation, speech)

    #expect(dictation.history.items.count == 1)
    #expect(dictation.backgroundTask == .invalid)
    #expect(dictation.state == .needsApp)
  }
}

/// While the speech model loads for the first time, the keyboard's mic opens v2t instead of recording.
@MainActor struct ModelLoadingTests {
  let base = DictationEndTests()

  @Test func aFirstLoadKeepsTheMicFromRecording() async throws {
    let speech = StubSpeech()
    let dictation = try base.service(speech)
    await speech.holdTheNextLoad()
    let loading = Task { await dictation.prepareModel() }
    await speech.waitUntilHeld()

    dictation.warmUp()
    dictation.start()

    #expect(dictation.engineState == .loading)
    #expect(dictation.canDictate == false)
    #expect(base.defaults.bool(forKey: DictationChannel.modelMissingKey))
    #expect(dictation.state == .idle)
    await speech.release()
    await loading.value
    dictation.coolDown()
  }

  @Test func onceLoadedTheMicRecords() async throws {
    let speech = StubSpeech()
    let dictation = try base.service(speech)

    await dictation.prepareModel()

    #expect(dictation.canDictate)
    #expect(base.defaults.bool(forKey: DictationChannel.modelMissingKey) == false)
    #expect(try base.service(StubSpeech()).modelLoadedBefore)  // the next launch knows
  }

  /// A model that loaded here before reloads its compiled copy: a recording may start and wait for it, as the
  /// keyboard's first mic tap does when it launches v2t.
  @Test func aModelThatLoadedBeforeMayRecordWhileItReloads() async throws {
    let speech = StubSpeech()
    let dictation = try base.service(speech, loadedBefore: true)
    await speech.holdTheNextLoad()
    let loading = Task { await dictation.prepareModel() }
    await speech.waitUntilHeld()

    dictation.warmUp()
    dictation.start()

    #expect(dictation.canDictate)
    #expect(base.defaults.bool(forKey: DictationChannel.modelMissingKey) == false)
    #expect(dictation.state == .listening)
    await speech.release()
    await loading.value
    dictation.coolDown()
  }
}

/// The owner's device tiers (2026-11-12): A13 and A14 devices cannot dictate yet; A15 and A16 ones can, untested.
@MainActor struct DeviceTierDictationTests {
  let base = DictationEndTests()

  @Test func anUnsupportedIPhoneCannotDictateAndNeverLoadsTheModel() async throws {
    let speech = StubSpeech()
    let iPhone12Pro = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false, model: "iPhone13,3"))
    let dictation = try base.service(speech, loadedBefore: true, recommendation: iPhone12Pro)

    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()

    #expect(dictation.canDictate == false)
    #expect(base.defaults.bool(forKey: DictationChannel.modelMissingKey))
    #expect(dictation.engineState == .notDownloaded)
    #expect(dictation.state == .idle)
    #expect(dictation.recommendation.notSupportedMessage == "Dictation isn't supported on this iPhone yet. The keyboard still works for typing.")
    dictation.coolDown()
  }

  @Test func anUntestedIPhoneCanDictate() async throws {
    let speech = StubSpeech()
    let iPhone13 = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false, model: "iPhone14,5"))
    let dictation = try base.service(speech, recommendation: iPhone13)

    await dictation.prepareModel()
    dictation.warmUp()
    dictation.start()

    #expect(dictation.canDictate)
    #expect(base.defaults.bool(forKey: DictationChannel.modelMissingKey) == false)
    #expect(dictation.state == .listening)
    #expect(dictation.recommendation.untestedLine == "Not yet tested on this iPhone model.")
    dictation.coolDown()
  }
}
