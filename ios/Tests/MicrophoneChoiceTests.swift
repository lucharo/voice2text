import AVFAudio
import Foundation
import Testing
import UIKit
import V2TSpeech
@testable import V2T

/// An AudioSource that records nothing and counts how the session is started, switched and stopped.
final class SpyAudio: AudioSource, @unchecked Sendable {
  private(set) var running = false
  private(set) var calls: [String] = []
  private(set) var switchedTo: [MicrophoneChoice] = []
  private(set) var choice: MicrophoneChoice = .iPhone
  var recordedSamples: [Float] = [Float](repeating: 0.2, count: 16_000)
  var failWarmUp = false
  var failSwitch = false
  private(set) var permission: AVAudioApplication.recordPermission
  private let answer: AVAudioApplication.recordPermission
  /// `answer`: what the user says when asked for the microphone.
  init(_ permission: AVAudioApplication.recordPermission = .granted, answer: AVAudioApplication.recordPermission = .granted) {
    (self.permission, self.answer) = (permission, answer)
  }
  func askPermission() async { permission = answer }
  struct Refused: Error {}
  func warmUp() throws {
    calls.append("warmUp")
    if failWarmUp { throw Refused() }
    running = true
  }
  func switchMicrophone(to choice: MicrophoneChoice) throws {
    calls.append("switch:\(choice.rawValue)")
    switchedTo.append(choice)
    if failSwitch || failWarmUp { running = false; throw Refused() }
    self.choice = choice
  }
  func coolDown() { running = false; calls.append("coolDown") }
  func begin() { calls.append("begin") }
  func end() -> [Float] { calls.append("end"); return recordedSamples }
  func captured(from offset: Int) -> [Float] { [] }
  var level: Float { 0 }
  var microphone: Microphone? { running ? Microphone(name: choice == .connected ? "Spy Headset" : "Spy iPhone") : nil }
}

private final class ReadySpeech: SpeechModel, @unchecked Sendable {
  private let lock = NSLock()
  private var received: [[Float]] = []
  var lastSampleCount: Int { lock.withLock { received.last?.count ?? 0 } }
  func prepare(language: String, allowDownload: Bool, progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws {}
  func transcribe(_ samples: [Float], language: String) async throws -> String {
    lock.withLock { received.append(samples) }
    return "switched cleanly"
  }
  func unload() async {}
}

/// Changing Dictation › Microphone from the app or the keyboard: switches warm and live-listening sessions in
/// place without deactivating audio or losing already-captured speech (#127, #248).
@MainActor struct MicrophoneChoiceTests {
  let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-choice-\(UUID().uuidString)")
  let defaults: UserDefaults = {
    let suite = "v2t-choice-\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
  }()

  func service(_ spy: SpyAudio, loaded: Bool = false) -> DictationService {
    let model = dir.appending(path: "Models/model")
    if loaded { try? FileManager.default.createDirectory(at: model, withIntermediateDirectories: true) }
    let store = ModelStore(modelFolder: model, folders: [dir.appending(path: "Models")]) { _ in loaded }
    if loaded { store.markLoaded() }
    let rec = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false))
    let dictation = DictationService(
      recommendation: rec, history: History(file: dir.appending(path: "h.json")),
      dictionary: PersonalDictionary(file: dir.appending(path: "d.txt")), recorder: spy,
      store: store, engine: ReadySpeech(), defaults: defaults)
    dictation.refreshModelStorage()
    return dictation
  }

  @Test func anIdleWarmSessionSwitchesInPlaceWithoutDeactivating() {
    let spy = SpyAudio()
    let dictation = service(spy)
    dictation.warmUp()

    dictation.chooseMicrophone(.connected)

    #expect(spy.calls == ["warmUp", "switch:connected"])
    #expect(spy.running)
    #expect(dictation.microphone == Microphone(name: "Spy Headset"))
    #expect(dictation.microphoneChoice == .connected)
    dictation.coolDown()
  }

  /// iOS may end the app mid-session: the keyboard must not go on naming that session's microphone.
  @Test func openingTheAppForgetsTheLastSessionsMicrophone() {
    DictationChannel.writeMicrophone(Microphone(name: "Old Headset"), to: defaults)
    _ = service(SpyAudio(), loaded: true)
    #expect(DictationChannel.readMicrophone(from: defaults) == nil)
  }

  /// Switching while listening keeps the recording active, preserves captured audio and publishes the new mic (#248).
  @Test func aListeningSessionSwitchesMicrophoneLiveWithoutStopping() async {
    let spy = SpyAudio()
    let dictation = service(spy, loaded: true)
    await dictation.prepareModel(allowDownload: false)
    dictation.warmUp()
    dictation.start()
    #expect(dictation.state == .listening)
    #expect(dictation.microphone == Microphone(name: "Spy iPhone"))

    dictation.chooseMicrophone(.connected)

    #expect(dictation.state == .listening)
    #expect(spy.calls == ["warmUp", "begin", "switch:connected"])
    #expect(dictation.microphone == Microphone(name: "Spy Headset"))
    #expect(DictationChannel.readMicrophone(from: defaults) == Microphone(name: "Spy Headset"))

    // Reselecting the already-active microphone must be a no-op so capture is never interrupted (roborev #19565).
    dictation.chooseMicrophone(.connected)
    dictation.applyMicrophoneChoice()
    #expect(spy.calls == ["warmUp", "begin", "switch:connected"])
    dictation.coolDown()
  }

  /// A microphone choice saved from the keyboard while the warm app session is transcribing waits until the session
  /// returns to idle, then applies automatically so the next recording uses the new microphone (#248, roborev #19576).
  @Test func aChoiceSavedWhileTranscribingAppliesOnReturnToIdle() async throws {
    let spy = SpyAudio()
    let dictation = service(spy, loaded: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    dictation.warmUp()
    dictation.start()
    dictation.stop()
    #expect(dictation.state == .transcribing)

    // Keyboard saves .connected and signals while the app is transcribing: must defer until idle.
    Settings(defaults: defaults).microphoneChoice = .connected
    dictation.applyMicrophoneChoice()
    #expect(spy.switchedTo.isEmpty)
    #expect(dictation.microphoneChoice == .connected)

    // Returning to idle applies the deferred choice once; reapplying afterwards stays a no-op.
    for _ in 0..<60 where dictation.state != .idle {
      try? await Task.sleep(for: .milliseconds(25))
    }
    #expect(dictation.state == .idle)
    #expect(spy.switchedTo == [.connected])
    #expect(dictation.microphone == Microphone(name: "Spy Headset"))

    dictation.applyMicrophoneChoice()
    #expect(spy.switchedTo == [.connected])
    dictation.coolDown()
  }

  /// If switching fails mid-dictation, audioLost keeps and transcribes what was already recorded (#248, #273).
  @Test func aFailedSwitchWhileListeningPreservesCapturedSpeech() async throws {
    let spy = SpyAudio()
    let dictation = service(spy, loaded: true)
    await dictation.prepareModel(allowDownload: false)
    dictation.warmUp()
    dictation.start()
    spy.failSwitch = true

    dictation.chooseMicrophone(.connected)

    let deadline = Date().addingTimeInterval(5)
    while dictation.lastText.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(dictation.lastText == "switched cleanly")
    #expect(dictation.state == .needsApp)
  }

  /// Real `Recorder`: a failed mid-dictation `switchMicrophone` releases the audio session without discarding
  /// already-captured samples, so `DictationService.audioLost()` retrieves and transcribes them (roborev #19562).
  @Test func realRecorderPreservesCapturedSamplesWhenMidDictationSwitchFails() async throws {
    let recorder = Recorder()
    let speech = ReadySpeech()
    var failNext = false
    recorder.reconfigureHook = { _, _ in
      if failNext { throw SpyAudio.Refused() }
    }
    let model = dir.appending(path: "Models/model")
    try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
    let store = ModelStore(modelFolder: model, folders: [dir.appending(path: "Models")]) { _ in true }
    store.markLoaded()
    let rec = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false))
    let dictation = DictationService(
      recommendation: rec, history: History(file: dir.appending(path: "h.json")),
      dictionary: PersonalDictionary(file: dir.appending(path: "d.txt")), recorder: recorder,
      store: store, engine: speech, defaults: defaults)
    dictation.refreshModelStorage()
    await dictation.prepareModel(allowDownload: false)

    dictation.warmUp()
    dictation.start()
    let recorded = [Float](repeating: 0.25, count: 16_000)
    recorder.appendConverted(recorded)
    failNext = true

    dictation.chooseMicrophone(.connected)

    let deadline = Date().addingTimeInterval(5)
    while dictation.lastText.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(dictation.lastText == "switched cleanly")
    #expect(speech.lastSampleCount == recorded.count)
    #expect(recorder.running == false)
    #expect(dictation.state == .needsApp)
  }

  /// A failed switch while idle ends the warm session cleanly rather than leaving its heartbeat running.
  @Test func aFailedRestartEndsTheSession() {
    let spy = SpyAudio()
    let dictation = service(spy)
    dictation.warmUp()
    spy.failSwitch = true

    dictation.chooseMicrophone(.connected)

    #expect(dictation.state == .needsApp)
    #expect(dictation.warmUntil == nil)
    #expect(spy.running == false)
  }

  @Test func noSessionMeansNothingRestarts() {
    let spy = SpyAudio()
    let dictation = service(spy)

    dictation.applyMicrophoneChoice()

    #expect(spy.calls == [])
  }

  @Test func theMicrophoneChangesWhenIdleOffOrListening() {
    let states: [DictationState] = [.idle, .needsApp, .listening, .transcribing, .cleaningUp, .unavailable]

    #expect(states.filter(DictationService.allowsMicrophoneChange) == [.idle, .needsApp, .listening])
  }

  @Test func theChoicePersists() {
    let defaults = UserDefaults(suiteName: "v2t-choice-\(UUID().uuidString)")!

    Settings(defaults: defaults).microphoneChoice = .connected

    #expect(Settings(defaults: defaults).microphoneChoice == .connected)
  }

  /// RecordingPanel's inline microphone picker opens on tap, expands compact strip height, reports the chosen
  /// option and closes on selection or when leaving listening (#248).
  @Test func recordingPanelPickerOpensChoosesAndCloses() {
    var choice: MicrophoneChoice = .iPhone
    var chosen: [MicrophoneChoice] = []
    var toggles = 0
    let panel = RecordingPanel(isCompact: true)
    panel.microphoneSource = { Microphone(name: choice == .connected ? "AirPods Pro" : "iPhone Microphone") }
    panel.microphoneChoiceSource = { choice }
    panel.onChooseMicrophone = { c in choice = c; chosen.append(c) }
    panel.onPickerToggle = { toggles += 1 }
    panel.frame = CGRect(x: 0, y: 0, width: 402, height: RecordingPanel.stripHeight)
    panel.show(.listening, bottomRow: .zero)
    panel.layoutIfNeeded()
    defer { panel.hide() }

    #expect(!panel.pickerOpen)
    #expect(panel.preferredCompactHeight == RecordingPanel.stripHeight)
    #expect(panel.mic.accessibilityLabel == "Microphone: iPhone Microphone")

    panel.togglePicker()
    panel.frame = CGRect(x: 0, y: 0, width: 402, height: panel.preferredCompactHeight)
    panel.layoutIfNeeded()
    #expect(panel.pickerOpen)
    #expect(!panel.pickerStrip.isHidden)
    #expect(panel.preferredCompactHeight == RecordingPanel.stripHeight + MicrophonePickerStrip.height)
    #expect(toggles == 1)
    #expect(panel.pickerStrip.button(for: .iPhone).isSelected)
    #expect(!panel.pickerStrip.button(for: .connected).isSelected)
    #expect(!panel.pickerStrip.frame.intersects(panel.mic.frame))

    // Choosing "Connected headset" saves the choice, closes the picker and updates the mic label.
    panel.pickerStrip.button(for: .connected).sendActions(for: .touchUpInside)
    #expect(chosen == [.connected])
    #expect(!panel.pickerOpen)
    #expect(panel.pickerStrip.isHidden)
    #expect(panel.preferredCompactHeight == RecordingPanel.stripHeight)
    #expect(panel.mic.accessibilityLabel == "Microphone: AirPods Pro")

    // Leaving .listening automatically collapses an open picker.
    panel.togglePicker()
    #expect(panel.pickerOpen)
    panel.show(.transcribing, bottomRow: .zero)
    #expect(!panel.pickerOpen)
    #expect(panel.pickerStrip.isHidden)
  }

  /// On iPad, the inline microphone picker sits below the top bar without overlapping the header controls (#248).
  @Test func iPadRecordingPanelPickerLaysOutBelowHeader() {
    let panel = RecordingPanel(isCompact: false)
    panel.microphoneSource = { Microphone(name: "iPad Microphone") }
    panel.microphoneChoiceSource = { .iPhone }
    panel.frame = CGRect(x: 0, y: 0, width: 820, height: 260)
    panel.show(.listening, bottomRow: CGRect(x: 0, y: 205, width: 820, height: 50))
    panel.togglePicker()
    panel.layoutIfNeeded()
    defer { panel.hide() }

    #expect(panel.pickerOpen)
    #expect(!panel.pickerStrip.isHidden)
    #expect(panel.pickerStrip.frame.minY >= panel.mic.frame.maxY - 2)
    #expect(panel.pickerStrip.frame.maxX <= panel.bounds.maxX)
  }

  private static func pcmBase64(samples count: Int, amplitude: Int16 = 4_000) -> String {
    var ints = [Int16](repeating: amplitude, count: count)
    return Data(bytes: &ints, count: ints.count * MemoryLayout<Int16>.size).base64EncodedString()
  }

  /// WebAudioCapture mid-dictation switch sends stop + next-generation start, ignores stale messages/timeouts from
  /// the prior generation, updates the microphone label and keeps samples captured before and after the switch (#248).
  @Test func webAudioSwitchPreservesSamplesAndFiltersStaleGenerations() throws {
    let capture = WebAudioCapture()
    var js: [String] = []
    var timeouts: [@MainActor () -> Void] = []
    var failures: [(String, Bool)] = []
    capture.pageExecutor = { js.append($0) }
    capture.timeoutScheduler = { _, action in timeouts.append(action) }
    capture.microphoneChoiceProvider = { .iPhone }
    capture.onFailure = { reason, heard in failures.append((reason, heard)) }

    capture.received(["t": "ready"])
    capture.begin()
    #expect(js == ["start(true, 1)"])
    #expect(timeouts.count == 1)

    capture.received(["t": "started", "g": 1, "label": "iPhone Microphone", "rate": 16_000.0])
    capture.received(["t": "pcm", "g": 1, "d": Self.pcmBase64(samples: 1_600, amplitude: 3_000)])
    #expect(capture.microphone == Microphone(name: "iPhone Microphone"))
    let beforeSwitch = capture.captured(from: 0).count
    #expect(beforeSwitch > 1_000)

    try capture.switchMicrophone(to: .connected)
    #expect(js == ["start(true, 1)", "stop()", "start(false, 2)"])
    #expect(timeouts.count == 2)

    // Stale messages and timeout from generation 1 must be ignored after switching to generation 2.
    capture.received(["t": "error", "g": 1, "name": "AbortError", "message": "old track closed"])
    capture.received(["t": "ended", "g": 1])
    timeouts[0]()
    #expect(failures.isEmpty)
    #expect(capture.running)

    // Replacement microphone produces audio on generation 2.
    capture.received(["t": "started", "g": 2, "label": "AirPods Pro", "rate": 16_000.0])
    capture.received(["t": "pcm", "g": 2, "d": Self.pcmBase64(samples: 1_600, amplitude: 5_000)])
    #expect(capture.microphone == Microphone(name: "AirPods Pro"))
    timeouts[1]()
    #expect(failures.isEmpty)

    let all = capture.end()
    #expect(all.count > beforeSwitch + 1_000)
    #expect(js.last == "stop()")
  }

  /// If a replacement microphone never delivers audio after switching mid-dictation, the new attempt's timeout still
  /// fires with heardAudio == true (stale generation-1 PCM cannot satisfy it) and LocalDictation transcribes the audio
  /// captured before the switch (#248, roborev #19571).
  @Test func webAudioSilentReplacementFailsWithHeardAudioAndPreservesSpeech() async throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let capture = WebAudioCapture()
    var timeouts: [@MainActor () -> Void] = []
    var failures: [(String, Bool)] = []
    capture.pageExecutor = { _ in }
    capture.timeoutScheduler = { _, action in timeouts.append(action) }
    capture.microphoneChoiceProvider = { .iPhone }
    capture.received(["t": "ready"])

    let speech = ReadySpeech()
    let loader = SpeechLoader(model: speech, language: { "en" }, defaults: defaults)
    let dictation = LocalDictation(
      source: capture,
      speech: loader,
      dictionary: PersonalDictionary(file: dir.appending(path: "dict.json")),
      cleaner: { nil },
      inbox: dir.appending(path: "inbox.json"),
      audio: dir.appending(path: "audio"),
      language: { "en" },
      microphoneChoice: { .iPhone }
    )
    var typed: [String] = []
    dictation.onText = { typed.append($0) }
    capture.onFailure = { reason, heard in
      failures.append((reason, heard))
      if heard { dictation.microphoneStopped() }
    }

    dictation.start()
    capture.received(["t": "started", "g": 1, "label": "iPhone Microphone", "rate": 16_000.0])
    capture.received(["t": "pcm", "g": 1, "d": Self.pcmBase64(samples: 4_000, amplitude: 4_000)])
    capture.received(["t": "pcm", "g": 1, "d": Self.pcmBase64(samples: 4_000, amplitude: 4_000)])
    let capturedBeforeSwitch = capture.captured(from: 0).count
    #expect(capturedBeforeSwitch == 8_000)
    #expect(timeouts.count == 1)

    dictation.switchMicrophone(to: .connected)
    #expect(timeouts.count == 2)

    // Stale PCM from generation 1 must not reset the generation-2 silence timeout or append samples.
    capture.received(["t": "pcm", "g": 1, "d": Self.pcmBase64(samples: 1_600, amplitude: 4_000)])
    timeouts[0]()
    #expect(failures.isEmpty)

    // Generation 2 remains silent: its timeout fires with heardAudio == true and preserves pre-switch speech.
    timeouts[1]()
    #expect(failures.count == 1)
    #expect(failures[0].1 == true)

    for _ in 0..<60 where dictation.state != .idle {
      try? await Task.sleep(for: .milliseconds(25))
    }
    #expect(dictation.state == .idle)
    #expect(speech.lastSampleCount == capturedBeforeSwitch)
    #expect(typed == ["switched cleanly"])
  }

  /// Switching microphone before the hidden web page reports "ready" sends the latest requested choice once ready.
  @Test func webAudioSwitchBeforePageReadyStartsLatestChoice() throws {
    let capture = WebAudioCapture()
    var js: [String] = []
    capture.pageExecutor = { js.append($0) }
    capture.timeoutScheduler = { _, _ in }
    capture.microphoneChoiceProvider = { .iPhone }

    capture.begin()
    try capture.switchMicrophone(to: .connected)
    #expect(js.isEmpty)

    capture.received(["t": "ready"])
    #expect(js == ["start(false, 2)"])
    _ = capture.end()
  }
}
