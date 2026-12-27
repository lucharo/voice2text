import Foundation
import Testing
@testable import V2T
import V2TKeyboardCore
import V2TSpeech

/// An AudioSource that records nothing (named apart from #127's SpyAudio, so both test files build together).
final class SilentAudio: AudioSource, @unchecked Sendable {
  private(set) var running = false
  private(set) var calls: [String] = []
  func warmUp() throws { running = true; calls.append("warmUp") }
  func coolDown() { running = false; calls.append("coolDown") }
  func begin() {}
  /// A stray tap's worth of audio, so finishing it needs no model.
  func end() -> [Float] { [Float](repeating: 0, count: 100) }
  func captured(from offset: Int) -> [Float] { [] }
  var level: Float { 0 }
  var microphone: Microphone? { nil }
}

/// A model that loads at once.
actor ModelThatLoads: SpeechModel {
  func prepare(language: String, allowDownload: Bool, progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws {}
  func unload() async {}
  func transcribe(_ samples: [Float], language: String) async throws -> String { "" }
}

/// A model whose load lasts until the test ends it.
actor HeldLoad: SpeechModel {
  private var loading = false, ended = false
  func prepare(language: String, allowDownload: Bool, progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws {
    loading = true
    while !ended { try await Task.sleep(for: .milliseconds(5)) }
  }
  func waitUntilLoading() async { while !loading { try? await Task.sleep(for: .milliseconds(5)) } }
  func finish() { ended = true }
  func unload() async {}
  func transcribe(_ samples: [Float], language: String) async throws -> String { "" }
}

/// Deleting the speech model never pulls it from under a dictation that is still being transcribed.
@Suite(.serialized) @MainActor struct ModelDeleteTests {
  let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-delete-\(UUID().uuidString)")

  /// One suite for the class, emptied per test (a generated name per test leaves a plist behind each run).
  let defaults: UserDefaults = {
    let d = UserDefaults(suiteName: "v2t-model-delete-tests")!
    d.removePersistentDomain(forName: "v2t-model-delete-tests")
    return d
  }()

  /// A service whose model is "on the device" and has loaded there before: a temporary folder with one file it
  /// requires.
  func service() throws -> DictationService {
    let model = dir.appending(path: "Models/model")
    try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 1_000).write(to: model.appending(path: "vocab.json"))
    let store = ModelStore(modelFolder: model, folders: [dir.appending(path: "Models")]) { ModelStore.hasAll(["vocab.json"], in: $0) }
    store.markLoaded()
    return DictationService(recommendation: .current, history: History(file: dir.appending(path: "h.json")),
                            dictionary: PersonalDictionary(file: dir.appending(path: "d.txt")), recorder: SilentAudio(), store: store,
                            defaults: defaults)
  }

  /// The keyboard is loading the model for a dictation of its own (#243): Delete keeps the files and says why; a mark
  /// left by a keyboard that ended mid-load (older than the timeout) does not block it.
  @Test func deleteWaitsWhileTheKeyboardLoadsTheModel() async throws {
    let dictation = try service()
    dictation.refreshModelStorage()
    defaults.set(Date().timeIntervalSince1970, forKey: DictationChannel.keyboardLoadingKey)

    await dictation.deleteModel()

    #expect(dictation.modelOnDevice)
    #expect(dictation.storageError == DictationService.keyboardLoadingMessage)

    defaults.set(Date().timeIntervalSince1970 - DictationChannel.keyboardLoadTimeout - 1, forKey: DictationChannel.keyboardLoadingKey)
    await dictation.deleteModel()

    #expect(dictation.modelOnDevice == false)
  }

  /// Stop, then the mic session stopped while that dictation is still being transcribed: Delete waits for it.
  @Test func deleteWaitsForATranscriptionLeftRunningAfterTheSessionStops() async throws {
    let dictation = try service()
    dictation.refreshModelStorage()
    dictation.warmUp()
    dictation.start()

    dictation.stop()
    dictation.coolDown()

    #expect(dictation.state == .needsApp)
    #expect(dictation.canDeleteModel == false)
    let deadline = Date().addingTimeInterval(10)
    while dictation.pendingTranscriptions > 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(dictation.pendingTranscriptions == 0)
    #expect(dictation.canDeleteModel)
  }

  @Test func deleteRemovesTheModelAndMarksItMissing() async throws {
    let dictation = try service()
    dictation.refreshModelStorage()
    #expect(dictation.modelOnDevice)

    await dictation.deleteModel()

    #expect(dictation.modelOnDevice == false)
    #expect(dictation.modelBytes == 0)
    #expect(defaults.bool(forKey: DictationChannel.modelMissingKey))
  }

  /// Two models on the device, dictation on Nano: Nemotron's files can go by themselves, and Nano still dictates.
  @Test func theModelNotInUseIsDeletedOnItsOwn() async throws {
    let dictation = try twoModels(engine: ModelThatLoads())
    await dictation.loadModelIfOnDevice()
    #expect([dictation.canDelete(.cohereNano), dictation.canDelete(.nemotron)] == [false, true])

    dictation.delete(.nemotron)

    #expect(dictation.modelUsage.parts.map(\.kind) == [.model(.cohereNano)])
    #expect(dictation.modelOnDevice)
    #expect(dictation.engineState == .ready)
    #expect(dictation.canDictate)
  }

  /// A keyboard opened before the switch may still read the other model.
  @Test func theModelNotInUseStaysWhileTheKeyboardLoadsOne() throws {
    let dictation = try twoModels(engine: ModelThatLoads())
    defaults.set(Date().timeIntervalSince1970, forKey: DictationChannel.keyboardLoadingKey)

    dictation.delete(.nemotron)

    #expect(dictation.modelUsage[.model(.nemotron)] != nil)
    #expect(dictation.storageError == DictationService.keyboardLoadingMessage)
  }

  @Test func aModelAnotherAppLoadedCannotBeDeleted() throws {
    let dictation = try twoModels(engine: ModelThatLoads())
    for name in ["nemotron", "nano"] { try Data().write(to: dir.appending(path: "Models/\(name)/.v2t-loaded-es.luischav.other")) }
    dictation.refreshModelStorage()

    dictation.delete(.nemotron)

    #expect(dictation.modelUsage[.model(.nemotron)]?.usedByAnotherApp == true)
    #expect(dictation.deleteBlock == .otherApp)
  }

  /// Once v2t's models are gone, another app's files in the shared folder leave nothing for Delete to free.
  @Test func deleteIsOffWhenOnlyOtherAppsFilesAreLeft() async throws {
    let dictation = try twoModels(engine: ModelThatLoads())
    let other = dir.appending(path: "Models/diarizer")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 1_000).write(to: other.appending(path: "weights.bin"))
    dictation.refreshModelStorage()
    #expect(dictation.canDeleteModel)

    await dictation.deleteModel()

    #expect(dictation.modelUsage.parts.map(\.kind) == [.shared])
    #expect(dictation.deleteBlock == .onlyOtherApps)
    #expect(dictation.canDeleteModel == false)
  }

  /// #480: straight after an update the model is loading, and Delete was grey without saying so.
  @Test func deleteSaysTheModelIsLoading() async throws {
    let held = HeldLoad()
    let dictation = try twoModels(engine: held)
    let load = Task { await dictation.loadModelIfOnDevice() }
    await held.waitUntilLoading()

    let whileLoading = dictation.deleteBlock
    await held.finish()
    await load.value

    #expect(whileLoading == .loading)
    #expect(dictation.deleteBlock == nil)
    #expect(dictation.canDeleteModel)
  }

  @Test func deleteSaysADictationIsRunning() throws {
    let dictation = try service()
    dictation.warmUp()
    dictation.start()
    #expect(dictation.deleteBlock == .listening)

    dictation.stop()
    #expect(dictation.deleteBlock == .transcribing)
  }

  /// While the keyboard debug log is on, each load writes what takes the space and how long the load took.
  @Test func aLoadWritesTheStorageLine() async throws {
    let folder = dir.appending(path: "KeyboardLog")
    let log = KeyboardDebugLog(directory: folder)
    log.start(until: .distantFuture)
    let dictation = try twoModels(engine: ModelThatLoads(), storageLog: { log })

    await dictation.loadModelIfOnDevice()

    var text = ""
    let deadline = Date().addingTimeInterval(10)
    while text.isEmpty, Date() < deadline {
      try await Task.sleep(for: .milliseconds(20))
      text = (try? String(contentsOf: folder.appending(path: KeyboardDebugLog.fileName), encoding: .utf8)) ?? ""
    }
    let line = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    #expect(line["e"] as? String == "storage")
    #expect(line["why"] as? String == "loaded")
    #expect(line["model"] as? String == "cohereNano")
    #expect(line["loaded_before"] as? Bool == false)
    #expect(line["load_s"] is Double)
    #expect(line["freed_bytes"] as? Int == 0)
    #expect(line["finished_removed"] as? Int == 0)
    #expect((line["parts"] as? [[String: Any]])?.map { $0["what"] as? String } == ["nemotron", "cohereNano"])
  }

  /// Nano in use and Nemotron beside it, one file each, in a folder other apps share.
  func twoModels(engine: any SpeechModel, storageLog: @escaping () -> KeyboardDebugLog? = { nil }) throws -> DictationService {
    let models = dir.appending(path: "Models"), nano = models.appending(path: "nano"), nemotron = models.appending(path: "nemotron")
    for folder in [nano, nemotron] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data(repeating: 1, count: 1_000).write(to: folder.appending(path: "vocab.json"))
    }
    let store = ModelStore(modelFolder: nano, folders: [models], models: [.cohereNano: [nano], .nemotron: [nemotron]], shared: models) {
      ModelStore.hasAll(["vocab.json"], in: $0)
    }
    let rec = Recommendation(speech: .cohereNano, cleanup: Recommendation.current.cleanup, measured: true, tier: .full)
    return DictationService(recommendation: rec, history: History(file: dir.appending(path: "h.json")),
                            dictionary: PersonalDictionary(file: dir.appending(path: "d.txt")), recorder: SilentAudio(), store: store,
                            engine: engine, speech: .cohereNano, defaults: defaults, storageLog: storageLog)
  }

  /// A model whose files are there but failed to load (damaged weights) cannot dictate either: the keyboard's
  /// mic then opens v2t on Try again rather than recording audio that cannot be transcribed.
  @Test func dictationNeedsAModelThatIsThereAndDidNotFailToLoad() {
    let cases: [(Bool, SpeechEngine.State)] = [
      (true, .ready), (true, .loading), (true, .notDownloaded), (true, .failed("damaged")), (false, .ready), (false, .notDownloaded),
    ]

    #expect(cases.map { DictationService.canDictate(supported: true, modelOnDevice: $0.0, engine: $0.1, loadedBefore: true) } == [true, true, true, false, false, false])
  }

  /// Until the model has loaded once on this device (its first load compiles it), only a ready model records.
  @Test func aModelNeverLoadedHereRecordsOnlyOnceReady() {
    let states: [SpeechEngine.State] = [.ready, .loading, .notDownloaded, .downloading(0.5), .failed("damaged")]

    #expect(states.map { DictationService.canDictate(supported: true, modelOnDevice: true, engine: $0, loadedBefore: false) } == [true, false, false, false, false])
  }
}
