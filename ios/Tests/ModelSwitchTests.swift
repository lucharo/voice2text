import AVFAudio
import Foundation
import Testing
@testable import V2T
import V2TSpeech

/// A speech model that loads at once (or fails) and transcribes nothing, recording what was asked of it.
final class StubModel: SpeechModel, @unchecked Sendable {
  var fails = false
  private(set) var prepared = false
  private(set) var unloaded = false
  init(fails: Bool = false) { self.fails = fails }
  func prepare(language: String, allowDownload: Bool, progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws {
    progress(.downloading(0.5))
    if fails { throw CocoaError(.fileReadNoPermission) }
    prepared = true
  }
  func unload() async { unloaded = true }
  func transcribe(_ samples: [Float], language: String) async throws -> String { "" }
}

/// A speech model whose download waits until the test ends it.
actor HeldDownload: SpeechModel {
  private var download: CheckedContinuation<Void, Never>?
  private var watcher: CheckedContinuation<Void, Never>?
  func prepare(language: String, allowDownload: Bool, progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws {
    await withCheckedContinuation {
      download = $0
      watcher?.resume()
      watcher = nil
    }
  }
  func waitUntilPreparing() async {
    guard download == nil else { return }
    await withCheckedContinuation { watcher = $0 }
  }
  func finish() {
    download?.resume()
    download = nil
  }
  func unload() async {}
  func transcribe(_ samples: [Float], language: String) async throws -> String { "" }
}

/// An update that brings a better model keeps the old one working, and one tap moves to the new one (#283).
@Suite(.serialized) @MainActor struct ModelSwitchTests {
  let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-switch-\(UUID().uuidString)")
  let defaults: UserDefaults = {
    let d = UserDefaults(suiteName: "v2t-model-switch-tests")!
    d.removePersistentDomain(forName: "v2t-model-switch-tests")
    return d
  }()

  /// A model's folder holding the one file its store requires, so it counts as on the device.
  func store(_ name: String, onDevice: Bool) throws -> ModelStore {
    let folder = dir.appending(path: "Models/\(name)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if onDevice { try Data(repeating: 1, count: 100).write(to: folder.appending(path: "vocab.json")) }
    return ModelStore(modelFolder: folder, folders: [dir.appending(path: "Models")]) { ModelStore.hasAll(["vocab.json"], in: $0) }
  }

  @Test func theBestModelIsUsedWhenItIsOnTheDeviceOrNothingIs() {
    #expect(DictationService.modelInUse(best: .nemotron) { _ in true } == .nemotron)
    #expect(DictationService.modelInUse(best: .nemotron) { _ in false } == .nemotron)
  }

  @Test func anOlderModelOnTheDeviceKeepsWorkingUntilTheSwitch() {
    #expect(DictationService.modelInUse(best: .nemotron) { $0 == .parakeet } == .parakeet)
  }

  /// A switch whose download finished but whose first load failed leaves both models' files on the device: the next
  /// launch keeps the model dictation last ran on, not the one that failed.
  @Test func aFailedSwitchKeepsTheOldModelAcrossLaunches() {
    #expect(DictationService.modelInUse(best: .nemotron, saved: .parakeet) { _ in true } == .parakeet)
  }

  @Test func aSavedModelWhoseFilesAreGoneGivesWayToTheBest() {
    #expect(DictationService.modelInUse(best: .nemotron, saved: .parakeet) { $0 == .nemotron } == .nemotron)
    #expect(DictationService.modelInUse(best: .nemotron, saved: .parakeet) { _ in false } == .nemotron)
  }

  /// Someone who dictated on Nemotron, the default before Cohere Nano, stays on it after the update, and no notice asks
  /// them to switch: Nano is the default for new users.
  @Test func anUpdateLeavesNemotronUsersOnNemotron() throws {
    #expect(DictationService.modelInUse(best: .cohereNano, saved: .nemotron) { $0 == .nemotron } == .nemotron)

    let rec = Recommendation.choose(for: .init(appleIntelligence: true, appleIntelligenceCompatible: true))
    let d = service(try store("nemotron", onDevice: true), speech: .nemotron, recommendation: rec) { _ in fatalError("no switch here") }

    #expect(d.recommendation.speech == .cohereNano)
    #expect(d.betterModel == nil)
  }

  @Test func thePermissionsRowCountsTheMicrophone() {
    #expect(PermissionsPage.summary(keyboardSeen: nil, microphone: .granted) == "Needs you")
    #expect(PermissionsPage.summary(keyboardSeen: .now, microphone: .denied) == "Needs you")
    #expect(PermissionsPage.summary(keyboardSeen: .now, microphone: .undetermined) == "Keyboard on")
    #expect(PermissionsPage.summary(keyboardSeen: .now, microphone: .granted) == "All on")
  }

  /// The recommendation names Nemotron, the device holds Parakeet: the notice shows, the switch loads Nemotron,
  /// tells the keyboard, and deletes Parakeet's files.
  @Test func switchingLoadsTheBetterModelAndDeletesTheOldOne() async throws {
    var rec = Recommendation.current
    rec = Recommendation(speech: .nemotron, cleanup: rec.cleanup, measured: rec.measured)
    let old = try store("parakeet", onDevice: true)
    let new = try store("nemotron", onDevice: true)
    let oldEngine = StubModel(), newEngine = StubModel()
    let d = DictationService(recommendation: rec, history: History(file: dir.appending(path: "h.json")),
                             dictionary: PersonalDictionary(file: dir.appending(path: "d.txt")), recorder: SilentAudio(),
                             store: old, engine: oldEngine, speech: .parakeet, makeModel: { _ in (newEngine, new) }, defaults: defaults)
    #expect(d.betterModel == .nemotron)

    await d.switchToBetterModel()

    #expect(newEngine.prepared)
    #expect(oldEngine.unloaded)
    #expect(d.speech == .nemotron)
    #expect(d.betterModel == nil)
    #expect(d.switchState == nil)
    #expect(d.engineState == .ready)
    #expect(defaults.string(forKey: DictationChannel.speechModelKey) == "nemotron")
    #expect(!FileManager.default.fileExists(atPath: old.modelFolder.path))
    #expect(FileManager.default.fileExists(atPath: new.modelFolder.path))
  }

  /// Picking Cohere Nano (Settings › Advanced) keeps the device's own model beside it, and no notice offers to undo
  /// the choice.
  @Test func aPickedModelKeepsBothModelsAndGoesBack() async throws {
    let own = try store("nemotron", onDevice: true), nano = try store("nano", onDevice: true)
    let d = service(own, speech: .nemotron) { $0 == .cohereNano ? (StubModel(), nano) : (StubModel(), own) }

    await d.pickModel(.cohereNano)

    #expect(d.speech == .cohereNano)
    #expect(d.betterModel == nil)
    #expect(defaults.string(forKey: DictationChannel.speechModelKey) == "cohereNano")
    #expect(own.isOnDevice && nano.isOnDevice)

    await d.pickModel(.nemotron)

    #expect(d.speech == .nemotron)
    #expect(d.switchState == nil)
    #expect(own.isOnDevice && nano.isOnDevice)
  }

  /// While Nemotron is fetched its row says how far it is, and dictation stays on Nano until it is ready.
  @Test func aSwitchSaysWhichModelItIsFetching() async throws {
    let nano = try store("nano", onDevice: true), nemotron = try store("nemotron", onDevice: true)
    let held = HeldDownload()
    let d = service(nano, speech: .cohereNano) { _ in (held, nemotron) }

    let picked = Task { await d.pickModel(.nemotron) }
    await held.waitUntilPreparing()
    let inUse = d.speech, fetching = d.switchingTo, preparing = d.switchState?.isPreparing
    await held.finish()
    await picked.value

    #expect(inUse == .cohereNano)
    #expect(fetching == .nemotron)
    #expect(preparing == true)
    #expect(d.speech == .nemotron)
    #expect(d.switchingTo == nil)
  }

  /// "Try again" needs to know which model failed; picking the one in use again drops the failure.
  @Test func aFailedPickRemembersTheModelUntilTheOneInUseIsPicked() async throws {
    let nano = try store("nano", onDevice: true), nemotron = try store("nemotron", onDevice: false)
    let d = service(nano, speech: .cohereNano) { _ in (StubModel(fails: true), nemotron) }

    await d.pickModel(.nemotron)

    #expect(d.switchState?.isFailed == true)
    #expect(d.switchingTo == .nemotron)

    await d.pickModel(.cohereNano)

    #expect(d.switchState == nil)
    #expect(d.switchingTo == nil)
  }

  /// A device with one model to pick, left on Cohere Nano by an earlier test build, is offered its own model again.
  @Test func aModelThisDeviceIsNotOfferedGivesWayToItsOwn() throws {
    let d = service(try store("nano", onDevice: true), speech: .cohereNano, tier: .untested) { _ in fatalError("no switch here") }

    #expect(d.betterModel == .nemotron)
  }

  /// Deleting takes every model's files: the download offered next is the device's own model.
  @Test func deletingTheModelsGoesBackToTheDevicesOwn() async throws {
    let own = try store("nemotron", onDevice: false)
    let d = service(try store("nano", onDevice: true), speech: .cohereNano) { _ in (StubModel(), own) }

    await d.deleteModel()

    #expect(d.speech == .nemotron)
    #expect(d.modelOnDevice == false)
    #expect(defaults.string(forKey: DictationChannel.speechModelKey) == "nemotron")
  }

  func service(_ store: ModelStore, speech: SpeechEngine.Model, tier: Recommendation.Tier = .full, recommendation: Recommendation? = nil,
               makeModel: @escaping (SpeechEngine.Model) -> (any SpeechModel, ModelStore)) -> DictationService {
    let rec = recommendation ?? Recommendation(speech: .nemotron, cleanup: Recommendation.current.cleanup, measured: true, tier: tier)
    return DictationService(recommendation: rec, history: History(file: dir.appending(path: "h.json")),
                            dictionary: PersonalDictionary(file: dir.appending(path: "d.txt")), recorder: SilentAudio(),
                            store: store, engine: StubModel(), speech: speech, makeModel: makeModel, defaults: defaults)
  }

  /// A failed download leaves the old model in use and says why; the notice can be tapped again.
  @Test func aFailedSwitchKeepsTheOldModel() async throws {
    var rec = Recommendation.current
    rec = Recommendation(speech: .nemotron, cleanup: rec.cleanup, measured: rec.measured)
    let old = try store("parakeet", onDevice: true)
    let new = try store("nemotron", onDevice: false)
    let d = DictationService(recommendation: rec, history: History(file: dir.appending(path: "h.json")),
                             dictionary: PersonalDictionary(file: dir.appending(path: "d.txt")), recorder: SilentAudio(),
                             store: old, engine: StubModel(), speech: .parakeet, makeModel: { _ in (StubModel(fails: true), new) },
                             defaults: defaults)

    await d.switchToBetterModel()

    #expect(d.speech == .parakeet)
    #expect(d.betterModel == .nemotron)
    #expect(d.switchState?.isFailed == true)
    #expect(FileManager.default.fileExists(atPath: old.modelFolder.appending(path: "vocab.json").path))
  }
}
