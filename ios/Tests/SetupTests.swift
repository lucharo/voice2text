import AVFAudio
import Foundation
import Testing
@testable import V2T

/// Which setup steps show, and what the app learns about the keyboard from iOS.
struct SetupTests {
  func steps(dictates: Bool = true, microphone: AVAudioApplication.recordPermission = .undetermined, speechReady: Bool = false) -> [OnboardingView.Step] {
    var all: [OnboardingView.Step] = [.welcome]
    while let next = OnboardingView.following(all.last!, dictates: dictates, microphone: microphone, speechReady: speechReady) { all.append(next) }
    return all
  }

  @Test func setupAsksForTheMicrophoneBeforeTheDownload() {
    #expect(steps() == [.welcome, .keyboard, .microphone, .speech])
    #expect(steps(speechReady: true) == [.welcome, .keyboard, .microphone])
  }

  @Test func setupLeavesOutWhatIsDoneOrNotSupported() {
    #expect(steps(microphone: .granted) == [.welcome, .keyboard, .speech])
    #expect(steps(dictates: false) == [.welcome, .keyboard])
  }

  @Test func aMicrophoneTurnedOffKeepsItsStep() {
    #expect(steps(microphone: .denied).contains(.microphone))
  }

  @Test func theKeyboardIsFoundAmongTheOnesTurnedOn() {
    let app = "es.luischav.v2t"
    #expect(KeyboardSetup.isAdded(["en_GB@sw=QWERTY;hw=Automatic", "es.luischav.v2t.keyboard"], app: app) == true)
    #expect(KeyboardSetup.isAdded(["en_GB@sw=QWERTY;hw=Automatic"], app: app) == false)
    #expect(KeyboardSetup.isAdded(nil, app: app) == nil)
  }

  @Test func removingTheKeyboardForgetsItsFullAccess() {
    let settings = Settings(defaults: UserDefaults(suiteName: "v2t-setup-\(UUID().uuidString)")!)
    settings.keyboardFullAccessSeen = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(KeyboardSetup.fullAccessSeen(settings: settings, added: true) != nil)
    #expect(KeyboardSetup.fullAccessSeen(settings: settings, added: nil) != nil)
    #expect(KeyboardSetup.fullAccessSeen(settings: settings, added: false) == nil)
    #expect(KeyboardSetup.fullAccessSeen(settings: settings, added: true) == nil)  // and added again, it starts over
  }

  @Test func aLateWordOfLostFullAccessDoesNotUndoAGrantSince() {
    let settings = Settings(defaults: UserDefaults(suiteName: "v2t-setup-\(UUID().uuidString)")!)
    let before = Date(timeIntervalSince1970: 1_800_000_000), since = before.addingTimeInterval(60)
    settings.keyboardFullAccessSeen = since
    #expect(KeyboardSetup.fullAccessLost(settings: settings, known: before) == since)
    #expect(KeyboardSetup.fullAccessLost(settings: settings, known: since) == nil)
    #expect(settings.keyboardFullAccessSeen == nil)
  }
}

/// The keyboard's mic opens v2t before the microphone has ever been allowed, or when it cannot start.
@MainActor struct MicrophonePermissionTests {
  func launched(_ recorder: SpyAudio) async throws -> DictationService {
    let dictation = try DictationEndTests().service(StubSpeech(), recorder: recorder)
    await dictation.prepareModel()
    dictation.handleKeyboardLaunch()
    return dictation
  }

  func answered(_ dictation: DictationService) async throws {
    let deadline = Date().addingTimeInterval(5)
    while dictation.microphoneProblem == .asking, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
  }

  @Test func recordingWaitsForTheAnswer() async throws {
    let recorder = SpyAudio(.undetermined)
    let dictation = try await launched(recorder)
    #expect(dictation.microphoneProblem == .asking)
    #expect(!recorder.running)
    try await answered(dictation)
    #expect(dictation.microphoneProblem == nil)
    #expect(dictation.state == .listening)
  }

  @Test func aNoIsSaidAndNothingRecords() async throws {
    let recorder = SpyAudio(.undetermined, answer: .denied)
    let dictation = try await launched(recorder)
    try await answered(dictation)
    #expect(dictation.microphoneProblem == .denied)
    #expect(dictation.state == .needsApp)
    #expect(!recorder.running)
  }

  @Test func aMicrophoneThatWillNotStartIsSaid() async throws {
    let recorder = SpyAudio()
    recorder.failWarmUp = true
    let dictation = try await launched(recorder)
    #expect(dictation.microphoneProblem == .failed)
    #expect(dictation.state == .needsApp)
  }

  @Test func aNoteThatRecordsMeanwhileClearsAnEarlierFailure() async throws {
    let recorder = SpyAudio()
    recorder.failWarmUp = true
    let dictation = try await launched(recorder)
    recorder.failWarmUp = false
    let note = try dictation.beginNote(language: "en") {}
    dictation.handleKeyboardLaunch()
    #expect(dictation.microphoneProblem == nil)
    note.abandon(); _ = dictation.endNoteAudio(); dictation.releaseNoteModel()
  }
}
