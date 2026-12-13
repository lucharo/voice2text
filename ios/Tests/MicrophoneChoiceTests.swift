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
}
