import Foundation
import Network
import os
import Testing
import V2TCleanup
import V2TLocalCleanup
@testable import V2T

/// What the downloaded model is asked and answers, standing in for the Neural Engine.
actor FakeLocalModel {
  var asked: [String] = []
  /// Chunks answered with this text instead of a copy.
  var answers: [String: String] = [:]
  var capped: Set<String> = []
  var failing: Set<String> = []
  func set(answers: [String: String] = [:], capped: Set<String> = [], failing: Set<String> = []) {
    self.answers = answers
    self.capped = capped
    self.failing = failing
  }
  func clean(_ chunk: String) throws -> (text: String, capped: Bool) {
    asked.append(chunk)
    if failing.contains(chunk) { throw CancellationError() }
    return (answers[chunk] ?? chunk, capped.contains(chunk))
  }
}

/// `LocalCleanupHook.run` is one value for the whole app, and a service with the model on the device sets it: every
/// test here runs one at a time and puts it back.
@Suite(.serialized) struct LocalCleanupTests {

/// The cleaner with the downloaded model picked: its chunks and today's guards.
struct Cleaning {
  func withModel(_ model: FakeLocalModel, _ body: () async throws -> Void) async rethrows {
    let saved = LocalCleanupHook.run
    LocalCleanupHook.run = { chunk, _ in try await model.clean(chunk) }
    defer { LocalCleanupHook.run = saved }
    try await body()
  }

  @Test func cleansInSixtyWordChunks() async {
    let model = FakeLocalModel()
    let sentence = Array(repeating: "word", count: 39).joined(separator: " ") + "."  // 40 words
    await withModel(model) {
      _ = await Cleaner(kind: .localModel).clean([sentence, sentence, sentence].joined(separator: " "), terms: [])
    }
    #expect(await model.asked == [sentence, sentence, sentence])  // 80 words would pass 60: one sentence each
  }

  @Test func eachAnswerPassesTheSpokenWordsGuard() async {
    let model = FakeLocalModel()
    let heard = "um so we ship the release on Monday"
    // the model also dropped "release": keep_spoken_words puts it back; the filler stays out
    await model.set(answers: [heard: "So we ship the on Monday."])
    let out = await withModelResult(model) { await Cleaner(kind: .localModel).cleanReporting(heard, terms: []) }
    #expect(out.text == keepSpokenWords(raw: heard, clean: "So we ship the on Monday.", vocabulary: [], disfluencies: true).text)
    #expect(out.text.contains("release"))
    #expect(out.answered)
  }

  @Test func aChunkCutOffAtItsCapIsKeptAsHeardButCountsAsAnswered() async {
    let model = FakeLocalModel()
    let heard = "um so we ship it"
    await model.set(answers: [heard: "So we"], capped: [heard])
    let out = await withModelResult(model) { await Cleaner(kind: .localModel).cleanReporting(heard, terms: []) }
    #expect(out.text == heard)
    #expect(out.answered)
  }

  @Test func aFailedChunkIsKeptAsHeardAndCountsAsNotAnswered() async {
    let model = FakeLocalModel()
    let heard = "um so we ship it"
    await model.set(failing: [heard])
    let out = await withModelResult(model) { await Cleaner(kind: .localModel).cleanReporting(heard, terms: []) }
    #expect(out.text == heard)
    #expect(!out.answered)
  }

  /// As in the keyboard, where the app never sets the hook.
  @Test func withoutTheModelTheWordsStayAsHeard() async {
    let saved = LocalCleanupHook.run
    LocalCleanupHook.run = nil
    defer { LocalCleanupHook.run = saved }
    let out = await Cleaner(kind: .localModel).cleanReporting("um so we ship it", terms: [])
    #expect(out.text == "um so we ship it")
    #expect(!out.answered)
  }

  func withModelResult(_ model: FakeLocalModel, _ body: () async -> (text: String, answered: Bool)) async -> (text: String, answered: Bool) {
    let saved = LocalCleanupHook.run
    LocalCleanupHook.run = { chunk, _ in try await model.clean(chunk) }
    defer { LocalCleanupHook.run = saved }
    return await body()
  }
}

/// The keyboard's own dictation cannot run the downloaded model: it keeps Apple's model until the picked model is on
/// the device, as the app does, then gives the words as heard plus replacements.
struct KeyboardCleanup {
  let defaults = UserDefaults(suiteName: "v2t-keyboard-cleanup-\(UUID().uuidString)")!
  let appleOn = Recommendation.choose(for: .init(appleIntelligence: true, appleIntelligenceCompatible: true))
  let appleOff = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false))

  @Test func keepsApplesModelUntilThePickedModelIsOnTheDevice() {
    let s = Settings(defaults: defaults)
    #expect(Cleaner.forKeyboard(appleOn, settings: s)?.kind == .appleIntelligence)
    s.localCleanupPicked = true  // picked, still downloading
    #expect(Cleaner.forKeyboard(appleOn, settings: s)?.kind == .appleIntelligence)
    s.localCleanupUsable = true  // on the device
    #expect(Cleaner.forKeyboard(appleOn, settings: s) == nil)
    s.localCleanupPicked = false  // Apple's picked again, the model kept
    #expect(Cleaner.forKeyboard(appleOn, settings: s)?.kind == .appleIntelligence)
  }

  @Test func noCleanupWhenItIsOffOrThereIsNoAppleIntelligence() {
    let s = Settings(defaults: defaults)
    #expect(Cleaner.forKeyboard(appleOff, settings: s) == nil)
    s.cleanupEnabled = false
    #expect(Cleaner.forKeyboard(appleOn, settings: s) == nil)
  }
}

/// Which cleanup the app runs, from the pick, Apple Intelligence and whether the model is on the device.
@MainActor final class Service {
  /// A service with the model on the device hands its engine to the cleaner: take it back after each test.
  deinit { LocalCleanupHook.run = nil }
  let defaults = UserDefaults(suiteName: "v2t-local-cleanup-\(UUID().uuidString)")!
  let root = FileManager.default.temporaryDirectory.appending(path: "v2t-local-cleanup-\(UUID().uuidString)")
  let appleOn = Recommendation.choose(for: .init(appleIntelligence: true, appleIntelligenceCompatible: true))
  let appleOff = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false))

  func service(downloaded: Bool) throws -> LocalCleanupService {
    let store = LocalCleanupStore(root: root.appending(path: UUID().uuidString))  // one folder per service
    if downloaded {
      for name in store.model.files {
        let file = name.hasSuffix(".mlmodelc") ? store.folder.appending(path: "\(name)/coremldata.bin") : store.folder.appending(path: name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
      }
    }
    return LocalCleanupService(store: store, settings: Settings(defaults: defaults))
  }

  @Test func applesModelStaysTheDefault() throws {
    let s = try service(downloaded: true)
    #expect(s.cleanup(for: appleOn) == .appleIntelligence)
  }

  /// What the keyboard reads: the model on the device and loading, not just picked.
  @Test func tellsTheKeyboardWhenTheModelIsUsable() async throws {
    #expect(!Settings(defaults: defaults).localCleanupUsable)
    _ = try service(downloaded: false)
    #expect(!Settings(defaults: defaults).localCleanupUsable)
    let s = try service(downloaded: true)
    #expect(Settings(defaults: defaults).localCleanupUsable)
    s.pick()  // stand-in files: the load fails
    await s.work?.value
    #expect(!Settings(defaults: defaults).localCleanupUsable)
    s.delete()
    #expect(!Settings(defaults: defaults).localCleanupUsable)
  }

  @Test func pickingTheDownloadedModelUsesItAndTellsTheKeyboard() throws {
    let s = try service(downloaded: true)
    s.pick()
    #expect(s.cleanup(for: appleOn) == .localModel)
    #expect(Settings(defaults: defaults).localCleanupPicked)
    s.unpick()
    #expect(s.cleanup(for: appleOn) == .appleIntelligence)
    #expect(!Settings(defaults: defaults).localCleanupPicked)
  }

  @Test func withoutAppleIntelligenceTheDownloadedModelRunsUnpicked() throws {
    #expect(try service(downloaded: true).cleanup(for: appleOff) == .localModel)
    #expect(try service(downloaded: false).cleanup(for: appleOff) == .dictionaryOnly)
  }

  /// Stand-in files the tokenizer cannot read: picking the model loads it, says it could not, and gives the cleanup
  /// back to Apple's model; Try again (the same pick) does the same rather than leaving it picked.
  @Test func aModelThatCannotLoadSaysSoAndGoesBackToApplesModel() async throws {
    let s = try service(downloaded: true)
    for _ in 0..<2 {
      s.pick()
      await s.work?.value
      #expect(s.phase == .failed(LocalCleanupService.loadFailedMessage))
      #expect(!s.picked)
      #expect(!Settings(defaults: defaults).localCleanupPicked)
      #expect(s.cleanup(for: appleOn) == .appleIntelligence)
      // nor does it run by itself where there is no Apple Intelligence: no cleanup, rather than a model that fails
      #expect(s.cleanup(for: appleOff) == .dictionaryOnly)
    }
  }

  /// A dictation (a recovered one, with no prewarm before it) is the first to load a model that will not load:
  /// the model stops being used, here on a device without Apple Intelligence where it ran by itself.
  @Test func aFailedLoadDuringADictationStopsUsingTheModel() async throws {
    let s = try service(downloaded: true)
    #expect(s.cleanup(for: appleOff) == .localModel)
    let run = try #require(LocalCleanupHook.run)

    await #expect(throws: LocalCleanupEngine.Failure.loadFailed) { _ = try await run("um so we ship it", .casual) }

    #expect(s.loadFailed)
    #expect(s.cleanup(for: appleOff) == .dictionaryOnly)
    #expect(s.phase == .failed(LocalCleanupService.loadFailedMessage))
  }

  /// Picked at an earlier launch, then failing in a dictation: the pick is cleared too, so the keyboard (which reads
  /// it) gets Apple's model back, and Settings shows why.
  @Test func aPickedModelThatFailsInADictationIsUnpicked() async throws {
    Settings(defaults: defaults).localCleanupPicked = true
    let s = try service(downloaded: true)
    #expect(s.cleanup(for: appleOn) == .localModel)
    let run = try #require(LocalCleanupHook.run)

    await #expect(throws: LocalCleanupEngine.Failure.loadFailed) { _ = try await run("um so we ship it", .casual) }

    #expect(!s.picked)
    #expect(!Settings(defaults: defaults).localCleanupPicked)
    #expect(s.cleanup(for: appleOn) == .appleIntelligence)
    #expect(s.phase == .failed(LocalCleanupService.loadFailedMessage))
  }

  /// Apple's model picked while the download runs, then Faster cleanup again before the first download has
  /// stopped: the newer pick stands, and its download starts once the old one has ended.
  @Test func aPickWhileTheLastDownloadIsStoppingIsKept() async throws {
    let server = try await StallServer.start()
    defer { server.stop() }
    let store = LocalCleanupStore(model: .qwen25.with(url: URL(string: "http://127.0.0.1:\(server.port)/model.aar")!),
                                  root: root.appending(path: UUID().uuidString))
    let s = LocalCleanupService(store: store, settings: Settings(defaults: defaults))
    s.pick()
    let first = try #require(s.work)
    s.unpick()
    s.pick()

    await first.value
    for _ in 0..<50 where s.work == nil { await Task.yield() }

    #expect(s.picked)
    #expect(Settings(defaults: defaults).localCleanupPicked)
    #expect(s.work != nil)  // the new pick's download
    #expect(s.phase == .downloading(0))
    s.unpick()
    await s.work?.value
  }

  /// The menu in Settings: what it shows, and what picking each writes for the keyboard to read.
  @Test func eachTidyChoiceShowsAsPickedAndIsKept() throws {
    let s = try service(downloaded: true), kept = Settings(defaults: defaults)
    #expect(s.tidy(for: appleOn) == .apple)  // a new install

    s.setTidy(.off)
    #expect(s.tidy(for: appleOn) == .off)
    #expect([kept.cleanupEnabled, kept.localCleanupPicked] == [false, false])

    s.setTidy(.faster)
    #expect(s.tidy(for: appleOn) == .faster)
    #expect([kept.cleanupEnabled, kept.localCleanupPicked] == [true, true])

    s.setTidy(.apple)
    #expect(s.tidy(for: appleOn) == .apple)
    #expect([kept.cleanupEnabled, kept.localCleanupPicked] == [true, false])
  }

  @Test func withoutAppleIntelligenceTidyIsOffUntilFasterCleanupIsThere() throws {
    #expect(try service(downloaded: false).tidy(for: appleOff) == .off)
    #expect(try service(downloaded: true).tidy(for: appleOff) == .faster)
  }

  /// Off while Faster cleanup downloads stops the download; the row says Faster cleanup from the moment it is picked.
  @Test func turningTidyOffStopsTheDownload() async throws {
    let server = try await StallServer.start()
    defer { server.stop() }
    let store = LocalCleanupStore(model: .qwen25.with(url: URL(string: "http://127.0.0.1:\(server.port)/model.aar")!),
                                  root: root.appending(path: UUID().uuidString))
    let s = LocalCleanupService(store: store, settings: Settings(defaults: defaults))
    s.setTidy(.faster)
    let download = try #require(s.work)
    #expect(s.tidy(for: appleOn) == .faster)

    s.setTidy(.off)
    await download.value

    #expect(s.tidy(for: appleOn) == .off)
    #expect(s.phase == .idle)
    #expect(s.work == nil)
  }

  /// Why Faster cleanup failed goes once something else is picked.
  @Test func pickingAnotherChoiceClearsTheFailure() async throws {
    let s = try service(downloaded: true)
    s.setTidy(.faster)  // stand-in files: the load fails
    await s.work?.value
    #expect(s.phase == .failed(LocalCleanupService.loadFailedMessage))

    s.setTidy(.apple)

    #expect(s.phase == .idle)
  }

  @Test func deletingGoesBackToApplesModel() throws {
    let s = try service(downloaded: true)
    s.pick()
    s.delete()
    #expect(!s.isReady)
    #expect(s.cleanup(for: appleOn) == .appleIntelligence)
    #expect(!Settings(defaults: defaults).localCleanupPicked)
    #expect(!FileManager.default.fileExists(atPath: s.store.root.path))
  }
}
}

/// Accepts connections on 127.0.0.1 and never answers, so a download stays in flight until it is cancelled.
final class StallServer: @unchecked Sendable {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "v2t.stall-server")
  private let lock = NSLock()
  private var connections: [NWConnection] = []
  var port: UInt16 { listener.port?.rawValue ?? 0 }

  private init() throws {
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    listener = try NWListener(using: params)
  }

  static func start() async throws -> StallServer {
    let s = try StallServer()
    s.listener.newConnectionHandler = { [weak s] c in
      guard let s else { return }
      s.lock.lock(); s.connections.append(c); s.lock.unlock()
      c.start(queue: s.queue)
    }
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      let done = OSAllocatedUnfairLock(initialState: false)
      s.listener.stateUpdateHandler = { state in
        let first = { done.withLock { d in defer { d = true }; return !d } }
        switch state {
        case .ready: if first() { c.resume() }
        case .failed(let e): if first() { c.resume(throwing: e) }
        default: break
        }
      }
      s.listener.start(queue: s.queue)
    }
    return s
  }

  func stop() {
    listener.cancel()
    lock.lock(); let all = connections; lock.unlock()
    for c in all { c.cancel() }
  }
}
