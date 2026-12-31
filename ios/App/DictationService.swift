import AVFoundation
import Foundation
import SwiftUI
import UIKit
import V2TPieces
import V2TKeyboardCore
import V2TSpeech

/// The app's side of dictation: a warm microphone session the keyboard drives over the App Group, on-device
/// transcription, the dictionary and cleanup, and the result sent back to the keyboard.
@MainActor final class DictationService: ObservableObject {
  /// Less than a quarter second is a stray tap.
  static let minimumSamples = 16_000 / 4
  @Published private(set) var state: DictationState = .needsApp
  @Published private(set) var progress: DictationProgress?
  @Published private(set) var resumeProgress: DictationProgress?

  private var progressAtStop: DictationProgress {
    engineState == .ready ? .finishing
      : .loading(since: now(), afterUpdate: SpeechLoadVersion(model: speech.rawValue).afterUpdate(in: defaults))
  }
  @Published private(set) var engineState: SpeechEngine.State = .notDownloaded {
    didSet { publishCanDictate() }  // a first load starting or ending changes what the keyboard's mic does
  }
  @Published private(set) var lastText = ""
  @Published private(set) var warmUntil: Date?
  /// The input the warm session records from, also sent to the keyboard; nil when the session is off.
  @Published private(set) var microphone: Microphone?
  /// Which microphone the user chose, kept in sync when the keyboard changes it (#248).
  @Published private(set) var microphoneChoice: MicrophoneChoice
  /// The choice currently applied to `recorder` while running, so reselecting it never restarts capture.
  private var appliedMicrophoneChoice: MicrophoneChoice?

  /// The speech model's files are on the device (downloaded only when the user asks, #124).
  @Published private(set) var modelOnDevice = false
  /// What the speech models take on the device, compiled copies included, by what it is.
  @Published private(set) var modelUsage = ModelUsage()
  var modelBytes: Int64 { modelUsage.bytes }
  /// The model has loaded on this device since it was downloaded, so loading it again reuses the copy Core ML
  /// compiled for this device the first time instead of compiling it.
  @Published private(set) var modelLoadedBefore = false
  /// Why deleting the model or the history failed, shown under the button.
  @Published private(set) var storageError: String?
  /// Deleting the model: no recording, preparation or second delete starts until it is done.
  @Published private(set) var deletingModel = false
  /// Dictations stopped but not yet transcribed. A cancelled one counts until its piece already in the model
  /// returns, so the model is never deleted under a decode still running.
  @Published private(set) var pendingTranscriptions = 0
  /// Set when the keyboard opened the app to start dictating: the screen asks the user to swipe back.
  @Published var cameFromKeyboard = false
  /// The unfinished dictation being transcribed from its kept recording now (#273).
  @Published private(set) var resuming: Dictation.ID?
  /// Why an unfinished dictation could not be transcribed, shown on its card in History.
  @Published private(set) var resumeErrors: [Dictation.ID: String] = [:]
  private var resumeTask: Task<Void, Never>?

  /// Re-read whenever the app comes forward, so turning Apple Intelligence on or off in Settings shows here.
  @Published private(set) var recommendation: Recommendation
  /// The cleanup model the user can download in Settings (#343).
  let localCleanup: LocalCleanupService
  /// What tidies each dictation: Apple's model, or the downloaded one when the user picked it (or the device has no
  /// Apple Intelligence), or none.
  var cleanup: Recommendation.Cleanup { localCleanup.cleanup(for: recommendation) }
  private let makeCleaner: (Recommendation.Cleanup) -> Cleaner
  /// The debug log its `storage` lines go to, nil while that log is off.
  private let storageLog: () -> KeyboardDebugLog?
  /// The speech model dictation runs on: the recommended one, or one already on the device while the recommended
  /// one is not (an update brought a better model). The old one keeps working until the user switches (#283).
  @Published private(set) var speech: SpeechEngine.Model
  /// The recommended model when the one in use is not among this device's choices: the home screen offers it in one tap.
  var betterModel: SpeechEngine.Model? {
    recommendation.tier == .notSupported || recommendation.speechChoices.contains(speech) ? nil : recommendation.speech
  }
  /// The switch to another model under way: its download and first load, while the old model keeps dictating.
  @Published private(set) var switchState: SpeechEngine.State?
  /// The model that switch is to, so its row says how far it is; nil with `switchState`.
  @Published private(set) var switchingTo: SpeechEngine.Model?
  /// Why the microphone is not recording, for the screen the keyboard's mic opens; nil while nothing is wrong.
  @Published private(set) var microphoneProblem: MicrophoneProblem?
  enum MicrophoneProblem {
    /// iOS's alert is up.
    case asking
    /// Turned off for v2t in Settings.
    case denied
    /// It would not start: a call or another app holds it.
    case failed
  }
  var microphoneDenied: Bool { recorder.permission == .denied }
  let history: History
  let dictionary: PersonalDictionary
  private var engine: any SpeechModel
  private var store: ModelStore
  /// Makes the engine and files for another model, for the switch to a better one; unit tests give their own.
  private let makeModel: (SpeechEngine.Model) -> (any SpeechModel, ModelStore)
  private let recorder: AudioSource
  private var noteInterrupted: (() -> Void)?
  @Published private var noteUsesModel = false
  /// The time now; unit tests move it on to reach the session's expiry.
  private let now: () -> Date
  private static func defaultRecorder() -> AudioSource {
    // a keyboard UI test's clip counts too: its mic key may still open the app (a model the keyboard cannot load)
    let env = ProcessInfo.processInfo.environment
    guard let path = env["V2T_FIXTURE_AUDIO"] ?? env["V2T_KEYBOARD_FIXTURE_AUDIO"] else { return Recorder() }
    // a test asked for the synthetic clip: never fall back to the real microphone
    guard let f = FixtureAudio(path: path) else { preconditionFailure("V2T_FIXTURE_AUDIO is set but unreadable: \(path)") }
    return f
  }
  private let defaults: UserDefaults
  private var observers: [DarwinObserver] = []
  private var notificationObservers: [NotificationObserver] = []
  private var heartbeat: Timer?
  /// Samples the microphone level 20 times a second while listening, for the keyboard's waveform.
  private var meter: Timer?
  private var levels: [Float] = []
  /// Counts model preparations, so a late progress report from an earlier one is dropped.
  private var prepareAttempt = 0
  /// The preparation under way, so a dictation that ends meanwhile waits for it instead of failing.
  private var preparing: Task<Void, Never>?
  /// Counts recordings; a transcription finishing after the session was reset and a new recording begun
  /// must not change that recording's state or type into the keyboard.
  private var recording = 0
  /// The keyboard request that started the current recording; the result carries it back.
  private var requestId = ""
  /// Transcribes the current recording in pieces while it is being made (#112).
  private var live: LiveTranscription?
  /// The speech language when the current recording began: its pieces, its History entry (#112).
  private var language = ""
  /// Cleans the current recording's settled sentences while it is recorded, when cleanup is on.
  private var liveCleanup: LiveCleanup?
  /// The current recording on disk, in case iOS ends v2t before it is transcribed.
  private var saved: SavedRecording?
  /// The stopped dictation being transcribed now, so Cancel or the end of the session can stop it.
  private var finishing: Finish?
  /// Dictations cancelled while recording and still transcribed for History after a newer one stopped (#378): the
  /// end of the session stops them too, but the keyboard's Cancel after Done only stops `finishing`.
  private var earlierFinishes: [Finish] = []
  private typealias Finish = (id: Int, task: Task<Void, Never>, live: LiveTranscription?, cleanup: LiveCleanup?, saved: SavedRecording)
  /// Keeps background execution alive while `finish()` completes after "Stop after each recording" cools down audio.
  private(set) var backgroundTask: UIBackgroundTaskIdentifier = .invalid  // read by tests

  /// `recorder`, `store`, `engine`, `defaults` and `now` are for unit tests; the app records from the
  /// microphone (or the UI tests' fixture clip) and transcribes with FluidAudio.
  init(recommendation: Recommendation, history: History, dictionary: PersonalDictionary, recorder: AudioSource? = nil, store: ModelStore? = nil,
       engine: (any SpeechModel)? = nil, speech: SpeechEngine.Model? = nil,
       makeModel: ((SpeechEngine.Model) -> (any SpeechModel, ModelStore))? = nil,
       defaults: UserDefaults = Settings.shared.defaults, now: @escaping () -> Date = Date.init,
       localCleanup: LocalCleanupService? = nil, makeCleaner: @escaping (Recommendation.Cleanup) -> Cleaner = { Cleaner(kind: $0) },
       storageLog: @escaping () -> KeyboardDebugLog? = StorageLog.current) {
    self.makeCleaner = makeCleaner
    self.storageLog = storageLog
    self.recorder = recorder ?? Self.defaultRecorder()
    self.recommendation = recommendation
    self.localCleanup = localCleanup ?? .shared
    self.history = history
    self.dictionary = dictionary
    let make = makeModel ?? { model in
      let models = Self.modelsDirectory(for: model)
      return (SpeechEngine(speech: model, modelsDirectory: models), .forDevice(model, modelsDirectory: models))
    }
    self.makeModel = make
    // tests that give their own store run the recommended model unless they name one
    let saved = defaults.string(forKey: DictationChannel.speechModelKey).flatMap(SpeechEngine.Model.init(rawValue:))
    let inUse = speech ?? (store != nil ? recommendation.speech : Self.modelInUse(best: recommendation.speech, saved: saved) { model in
      ModelStore.forDevice(model, modelsDirectory: Self.modelsDirectory(for: model)).isOnDevice
    })
    self.speech = inUse
    if let store {
      self.engine = engine ?? SpeechEngine(speech: inUse)  // a test's store: the engine never touches the App Group
      self.store = store
    } else {
      let (e, s) = make(inUse)
      self.engine = engine ?? e
      self.store = s
    }
    self.defaults = defaults
    self.microphoneChoice = Settings(defaults: defaults).microphoneChoice
    self.now = now
    observers = [
      DictationChannel.observe(DictationChannel.start) { [weak self] in self?.keyboardAskedToStart() },
      DictationChannel.observe(DictationChannel.stop) { [weak self] in self?.stop() },
      DictationChannel.observe(DictationChannel.cancel) { [weak self] in self?.cancelTranscription() },
      DictationChannel.observe(DictationChannel.microphoneChanged) { [weak self] in self?.applyMicrophoneChoice() },
    ]
    // a headset plugged in or AirPods connected mid-session can change the input
    let rawRecorder = self.recorder as? Recorder
    rawRecorder?.onUnexpectedStop = { [weak self] in
      self?.handleAudioLoss()
    }
    rawRecorder?.onRouteReconfigured = { [weak self] in self?.publishMicrophone() }
    notificationObservers = [
      NotificationObserver(AVAudioSession.routeChangeNotification) { [weak self] _ in
        MainActor.assumeIsolated { self?.publishMicrophone() }
      },
      NotificationObserver(AVAudioSession.interruptionNotification) { [weak self] note in
        let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        MainActor.assumeIsolated {
          guard let self, let typeValue, AVAudioSession.InterruptionType(rawValue: typeValue) == .began else { return }
          self.handleAudioLoss()
        }
      },
    ]
    refreshModelStorage()
  }

  private func publishMicrophone() {
    let mic = recorder.microphone
    guard mic != microphone else { return }
    microphone = mic
    DictationChannel.writeMicrophone(mic, to: defaults)
    DictationChannel.post(DictationChannel.changed)
  }

  func refreshRecommendation() {
    let r = Recommendation.current
    if r != recommendation { recommendation = r; publishCanDictate() }
    refreshMicrophoneChoice()
  }

  /// Syncs `microphoneChoice` from the App Group defaults (e.g. changed in the keyboard while v2t was suspended).
  func refreshMicrophoneChoice() {
    let stored = Settings(defaults: defaults).microphoneChoice
    if stored != microphoneChoice { microphoneChoice = stored }
  }

  /// The model to run: the one dictation last ran on (`saved`, written only once a model is ready) while its files
  /// are on the device, so a switch whose first load failed keeps the old model across launches; else the best one
  /// when its files are on the device or nothing is (it is the one to download); else the first other model on the
  /// device, until the user switches.
  nonisolated static func modelInUse(best: SpeechEngine.Model, saved: SpeechEngine.Model? = nil,
                                     onDevice: (SpeechEngine.Model) -> Bool) -> SpeechEngine.Model {
    if let saved, onDevice(saved) { return saved }
    if onDevice(best) { return best }
    return SpeechEngine.Model.allCases.first { $0 != best && onDevice($0) } ?? best
  }

  /// Nothing is recording, transcribing or loading, so the model can change under the service.
  private var modelIdle: Bool {
    pendingTranscriptions == 0 && resuming == nil && !engineState.isPreparing && state != .listening && state != .transcribing
      && !deletingModel && !noteUsesModel
  }

  /// Moves to the better model for good, deleting the old one's files. One tap from the home screen's notice (#283).
  func switchToBetterModel() async {
    guard let better = betterModel else { return }
    let old = store, oldModel = speech
    guard await switchModel(to: better) else { return }
    if !old.isUsedByAnotherApp(oldModel) { try? FileManager.default.removeItem(at: old.modelFolder) }
    refreshModelStorage()
  }

  /// Moves to a model picked in Advanced. Both models' files stay, so going back is quick.
  func pickModel(_ model: SpeechEngine.Model) async {
    if model == speech, switchState?.isFailed == true { (switchState, switchingTo) = (nil, nil) }
    guard model != speech else { return }
    _ = await switchModel(to: model)
    refreshModelStorage()  // a failed download's files count too
  }

  /// Downloads and loads `model` while the one in use keeps dictating, then swaps to it. False when that failed
  /// (`switchState` says why) or another switch is under way.
  private func switchModel(to model: SpeechEngine.Model) async -> Bool {
    guard !deletingModel, switchState == nil || switchState?.isFailed == true else { return false }
    let (newEngine, newStore) = makeModel(model)
    (switchState, switchingTo) = (.loading, model)
    let started = ContinuousClock.now, loadedBefore = newStore.hasLoaded
    do {
      try await newEngine.prepare(language: Settings.shared.speechLanguage, allowDownload: true) { s in
        Task { @MainActor in if self.switchState?.isPreparing == true { self.switchState = s } }
      }
    } catch {
      switchState = .failed(error.localizedDescription)
      return false
    }
    let elapsed = (ContinuousClock.now - started).seconds
    // a dictation that started during the download finishes on the old model first
    while !modelIdle { try? await Task.sleep(for: .milliseconds(200)) }
    let old = engine
    engine = newEngine
    store = newStore
    speech = model
    store.markLoaded()
    modelLoadedBefore = true
    engineState = .ready
    (switchState, switchingTo) = (nil, nil)
    afterLoad(seconds: elapsed, loadedBefore: loadedBefore)
    await old.unload()
    return true
  }

  // MARK: model

  /// The speech model's folder: FluidAudio/Models in the App Group's container, where another app of the group
  /// can load the same download. A download an earlier version made in v2t's own Application Support moves there
  /// first, and stays in use where it is while that move fails. Nil (v2t's own folder) without the App Group.
  static func modelsDirectory(for speech: SpeechEngine.Model) -> URL? {
    SpeechEngine.modelsDirectory(appGroup: Settings.group).map { SpeechEngine.moveDownload(of: speech, into: $0) }
  }

  /// Re-reads whether the model is on the device and its size, and tells the keyboard: without the model, its
  /// mic key opens v2t, which offers the download, instead of recording something it cannot transcribe.
  func refreshModelStorage() {
    modelOnDevice = store.isOnDevice
    modelUsage = store.usage()
    modelLoadedBefore = store.hasLoaded
    publishCanDictate()
  }

  private func publishCanDictate() {
    defaults.set(!canDictate, forKey: DictationChannel.modelMissingKey)
    defaults.set(speech.rawValue, forKey: DictationChannel.speechModelKey)
  }

  /// Dictation can record: the device's tier supports it, the model is on the device, did not fail to load
  /// (damaged files fail offline; only the user's Try again may repair them), and is not being loaded for the
  /// first time. Otherwise the keyboard's mic opens v2t on that screen.
  var canDictate: Bool {
    Self.canDictate(supported: recommendation.tier != .notSupported, modelOnDevice: modelOnDevice, engine: engineState, loadedBefore: modelLoadedBefore)
  }

  static func canDictate(supported: Bool, modelOnDevice: Bool, engine: SpeechEngine.State, loadedBefore: Bool) -> Bool {
    guard supported, modelOnDevice else { return false }
    switch engine {
    case .ready: return true
    case .failed: return false
    // not loaded yet: a model that loaded here before reuses its compiled copy, so a recording may start and
    // wait for the load (the keyboard's first mic tap launches v2t, which loads the model as it opens). The
    // first load compiles the model for this device's Neural Engine, which nobody has timed on older chips:
    // a recording made then could not be transcribed until it ends, so nothing records until it is done.
    default: return loadedBefore
    }
  }

  /// At launch: loads the model if it is on the device, offline; never starts a download (#124).
  func loadModelIfOnDevice() async {
    refreshModelStorage()
    guard modelOnDevice else { return }
    await prepareModel(allowDownload: false)
  }

  /// What keeps the speech models from being deleted now.
  enum DeleteBlock: String {
    case deleting, downloading, loading, switching, listening, transcribing, note, otherApp, onlyOtherApps

    /// The words under Delete.
    var reason: String {
      switch self {
      case .deleting: "Deleting…"
      case .downloading: "The speech model is downloading."
      case .loading: "The speech model is loading. Try again in a moment."
      case .switching: "v2t is changing speech models. Try again in a moment."
      case .listening: "You are dictating."
      case .transcribing: "v2t is still transcribing. Try again in a moment."
      case .note: "You are recording a note."
      case .otherApp: "Another app uses this speech model."
      case .onlyOtherApps: "What is left belongs to other apps."
      }
    }
  }

  /// Why Delete is off, or nil when any speech-model files left (a partial download, or what a failed delete left
  /// behind) can be deleted.
  var deleteBlock: DeleteBlock? {
    if deletingModel { return .deleting }
    if noteUsesModel { return .note }
    if state == .listening { return .listening }
    if state == .transcribing || pendingTranscriptions > 0 || resuming != nil { return .transcribing }
    if switchState?.isPreparing == true { return .switching }
    if case .downloading = engineState { return .downloading }
    if engineState.isPreparing { return .loading }
    if modelUsage[.model(speech)]?.usedByAnotherApp == true { return .otherApp }
    return modelBytes > 0 && !modelUsage.canFree ? .onlyOtherApps : nil
  }

  var canDeleteModel: Bool { modelBytes > 0 && deleteBlock == nil }

  /// A model that dictation does not run on can go while the one in use loads or transcribes; not while it is being
  /// fetched, nor when another app uses it.
  func canDelete(_ model: SpeechEngine.Model) -> Bool {
    model != speech && !deletingModel && !(switchingTo == model && switchState?.isPreparing == true)
      && modelUsage[.model(model)]?.usedByAnotherApp == false
  }

  /// Deletes the files of a model dictation does not run on; picking it again downloads it.
  func delete(_ model: SpeechEngine.Model) {
    guard canDelete(model) else { return }
    deleteUnused { try store.delete(model) }
  }

  /// Deletes files left in v2t's own folder by a model it no longer knows.
  func deleteLeftovers() { deleteUnused { try store.deleteLeftovers() } }

  private func deleteUnused(_ delete: () throws -> Void) {
    // a keyboard still on the model used before may be reading its files
    guard !DictationChannel.keyboardIsLoading(defaults, now: now()) else { storageError = Self.keyboardLoadingMessage; return }
    storageError = nil
    do { try delete() } catch { storageError = "Couldn't delete the model: \(error.localizedDescription)" }
    refreshModelStorage()
  }

  /// Settings shows Storage: its sizes are read again, and the debug log, when it is on, gets them.
  func storageShown() {
    refreshModelStorage()
    logStorage("shown", [.init("delete_block", deleteBlock.map { LogValue.s($0.rawValue) } ?? .null)])
  }

  private func afterLoad(seconds: Double, loadedBefore: Bool) {
    SpeechLoadVersion(model: speech.rawValue).loaded(in: defaults)
    let store = store
    let tidy = Task.detached(priority: .utility) { await ModelLoads.shared.tidyOnce(store) }
    Task { [weak self] in
      if await tidy.value.bytes > 0 { self?.refreshModelStorage() }
    }
    logStorage("loaded", [.init("load_s", .d(seconds)), .init("loaded_before", .b(loadedBefore))], tidy: tidy)
  }

  /// Writes one `storage` line, off the main actor as it walks the models' folders.
  private func logStorage(_ why: String, _ fields: [LogField], tidy: Task<ModelLoads.Tidy, Never>? = nil) {
    guard let log = storageLog() else { return }
    let head: [LogField] = [.init("why", .s(why)), .init("model", .s(speech.rawValue))] + StorageLog.build() + fields
    let store = store
    Task.detached(priority: .utility) {
      let freed = await tidy?.value
      log.log("storage", head + StorageLog.fields(of: store, freed: freed))
      log.flush(wait: true)
    }
  }

  /// Shown when Delete is tapped while the keyboard reads the model's files for a dictation of its own (#243).
  static let keyboardLoadingMessage = "The keyboard is loading the speech model for a dictation. Try again in a moment."

  /// Deletes the model's files and its compiled copy; dictation then needs a new download.
  func deleteModel() async {
    guard canDeleteModel else { return }
    // the keyboard is loading the model for a dictation it recorded itself: deleting now would lose that recording
    guard !DictationChannel.keyboardIsLoading(defaults, now: now()) else { storageError = Self.keyboardLoadingMessage; return }
    deletingModel = true
    defer { deletingModel = false }
    storageError = nil
    // mark it gone before the first await, so a keyboard start arriving meanwhile is refused
    modelOnDevice = false
    defaults.set(true, forKey: DictationChannel.modelMissingKey)
    await engine.unload()
    engineState = .notDownloaded
    do {
      try await ModelLoads.shared.delete(store) { [localCleanup] in await localCleanup.unloadBeforeCacheDeletion() }
    } catch { storageError = "Couldn't delete the model: \(error.localizedDescription)" }
    // every model's files are gone: the next download is the device's own model
    if speech != recommendation.speech {
      speech = recommendation.speech
      (engine, store) = makeModel(speech)
    }
    refreshModelStorage()
  }

  func clearHistory() {
    storageError = nil
    do { try history.clear() } catch { storageError = "Couldn't clear History: \(error.localizedDescription)" }
    ExportFiles.remove(HistoryJSONL.prefix)
  }

  /// Loads the model; `allowDownload` only from the user's Download or Try again.
  func prepareModel(allowDownload: Bool = true) async {
    // a device not supported yet never downloads or compiles the model (it would only heat the phone)
    guard engineState != .ready, !deletingModel, recommendation.tier != .notSupported else { return }
    if let preparing { await preparing.value; return }
    let task = Task { await self.loadModel(allowDownload: allowDownload) }
    preparing = task
    await task.value
    preparing = nil
  }

  private func loadModel(allowDownload: Bool) async {
    prepareAttempt += 1
    let attempt = prepareAttempt
    engineState = .loading  // a cached model only loads; the first download's progress replaces this
    let started = ContinuousClock.now, loadedBefore = store.hasLoaded
    do {
      try await engine.prepare(language: Settings.shared.speechLanguage, allowDownload: allowDownload) { s in
        Task { @MainActor in
          // a report that lands after ready or failed, or from an earlier attempt, never undoes it
          guard self.prepareAttempt == attempt, self.engineState.isPreparing else { return }
          self.engineState = s
        }
      }
      store.markLoaded()
      modelLoadedBefore = true
      engineState = .ready
      // a load that compiles again takes far longer than one that reuses its copy
      afterLoad(seconds: (ContinuousClock.now - started).seconds, loadedBefore: loadedBefore)
    } catch {
      engineState = .failed(error.localizedDescription)
    }
    refreshModelStorage()
  }

  // MARK: session

  /// Opens the microphone session and keeps it warm, asking for the microphone first if nobody has (call while the
  /// app is in front).
  func warmUp() { withPermission { self.openSession() } }

  /// Runs `body` once the user has answered iOS's microphone alert, at once if they already had.
  private func withPermission(_ body: @escaping () -> Void) {
    guard microphoneProblem != .asking else { return }
    guard recorder.permission == .undetermined else { body(); return }
    microphoneProblem = .asking
    Task {
      await recorder.askPermission()
      microphoneProblem = nil
      body()
    }
  }

  private func openSession() {
    guard !noteUsesModel else { return }
    guard !microphoneDenied else {
      microphoneProblem = .denied
      publish(.needsApp)
      return
    }
    do {
      let choice = Settings(defaults: defaults).microphoneChoice
      if microphoneChoice != choice { microphoneChoice = choice }
      try recorder.warmUp()
      microphoneProblem = nil
      appliedMicrophoneChoice = choice
      publishMicrophone()
      extendWarmth()
      publish(.idle)
      localCleanup.prewarm(for: recommendation)  // a dictation is coming: its cleanup should not wait for the load
      heartbeat?.invalidate()
      heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.beat() }
      }
      beat()
    } catch {
      appliedMicrophoneChoice = nil
      microphoneProblem = .failed
      publish(.needsApp)
    }
  }

  /// The user turned the microphone off: a dictation under way ends as at Done, and is typed.
  func turnOff() { handleAudioLoss() }

  /// Ends the session at once. A dictation still transcribing stops, so nothing keeps decoding, and waits in History.
  func coolDown() {
    if let noteInterrupted { noteInterrupted(); return }
    cancelTranscription(keep: true)
    earlierFinishes.forEach { abandon($0, keep: true) }
    earlierFinishes = []
    if let saved { keepUnfinished(saved) }
    saved = nil
    stopMeter()
    live?.abandon()
    live = nil
    liveCleanup?.abandon()
    liveCleanup = nil
    recorder.coolDown()
    appliedMicrophoneChoice = nil
    publishMicrophone()
    stopHeartbeat()
    endFinishBackgroundTask()
    publish(.needsApp)
  }

  /// The microphone went away (a call, Siri, an engine stopped by a route change, or `turnOff`). A dictation under way
  /// stops as at Done and is transcribed from what was recorded (#273); one already stopped keeps transcribing from the
  /// samples it has. Either way it still types its text; only the microphone is released, and the finish publishes the session
  /// as off. With no dictation under way the session ends as coolDown does.
  func audioLost() {  // internal for tests: the notifications that call it are system-wide
    if state == .listening { stop() }
    let busy = state == .transcribing || state == .cleaningUp
    // a dictation cancelled while recording leaves the keyboard idle but is still transcribed for History (#378)
    guard busy || pendingTranscriptions > 0 else { coolDown(); return }
    // the active audio session was what kept v2t running in the background: hold on until the text is typed
    if backgroundTask == .invalid { beginFinishBackgroundTask() }
    recorder.coolDown()
    appliedMicrophoneChoice = nil
    publishMicrophone()
    if !busy { publish(.needsApp) }
  }

  private func handleAudioLoss() {
    if let noteInterrupted { noteInterrupted() }
    else if recorder.running || state != .needsApp { audioLost() }
  }

  /// Whether the picker may change the microphone now: whenever idle, off or actively listening (#248),
  /// disabled only while transcribing, cleaning up or unavailable.
  static func allowsMicrophoneChange(_ state: DictationState) -> Bool {
    state == .idle || state == .needsApp || state == .listening
  }

  var canChangeMicrophone: Bool { !noteUsesModel && Self.allowsMicrophoneChange(state) }

  /// Saves `choice` and applies it immediately to a warm or listening session (#248).
  func chooseMicrophone(_ choice: MicrophoneChoice) {
    let settings = Settings(defaults: defaults)
    guard choice != microphoneChoice || choice != settings.microphoneChoice else { return }
    settings.microphoneChoice = choice
    microphoneChoice = choice
    applyMicrophoneChoice()
  }

  /// Applies `Settings.microphoneChoice` to a warm or listening session without deactivating audio, so it works
  /// both in the app and from the keyboard while v2t runs in the background (#248).
  func applyMicrophoneChoice() {
    let choice = Settings(defaults: defaults).microphoneChoice
    if microphoneChoice != choice { microphoneChoice = choice }
    guard canChangeMicrophone, recorder.running, state == .idle || state == .listening, choice != appliedMicrophoneChoice else { return }
    do {
      try recorder.switchMicrophone(to: choice)
      appliedMicrophoneChoice = choice
      publishMicrophone()
    } catch {
      appliedMicrophoneChoice = nil
      if state == .listening {
        audioLost()  // keeps and transcribes what was recorded so far (#273)
      } else {
        coolDown()   // a failed switch while idle leaves nothing running
      }
    }
  }

  /// The "keep the mic ready" setting changed: a session already on runs for the new length from now.
  func applyWarmSetting() {
    if recorder.running { extendWarmth() }
  }

  private var warmMinutes: Int {
    defaults.object(forKey: "warmMinutes") as? Int ?? Settings.defaultWarmMinutes
  }

  /// "Stop after each recording" turns the session off once a dictation ends; a session turned on and never used
  /// still turns off after the shortest timed choice, rather than staying on until turned off.
  static let stopAfterEachIdleMinutes = 5

  private func extendWarmth() {
    let minutes = warmMinutes < 0 ? Self.stopAfterEachIdleMinutes : warmMinutes
    warmUntil = minutes == 0 ? nil : now().addingTimeInterval(TimeInterval(minutes * 60))
  }

  /// Every second while the session is warm (internal for tests). Stop sets the session's time from Done, so a
  /// dictation still transcribing past it has run the whole of the user's warm time: it ends with the session
  /// rather than keeping the microphone on for ever.
  func beat() {
    if let until = warmUntil, now() > until, [.idle, .transcribing, .cleaningUp].contains(state) { coolDown(); return }
    defaults.set(Date().timeIntervalSince1970, forKey: DictationChannel.heartbeatKey)
  }

  /// The start notification: only one the keyboard asked for records (`DictationChannel.startAskedKey`).
  func keyboardAskedToStart() {
    guard DictationChannel.takeStart(from: defaults) else { return }
    start()
  }

  /// v2t://dictate opened the app: from the keyboard, it records at once; from anywhere else, nothing happens.
  func opened(_ url: URL) {
    guard DictationChannel.keyboardAsked(url, defaults: defaults) else { return }
    handleKeyboardLaunch()
  }

  /// The keyboard opened the app: start the session and begin recording at once, so the user can swipe back and keep
  /// talking.
  func handleKeyboardLaunch() {
    cameFromKeyboard = true
    guard canDictate else { return }  // the hand-off screen offers the download or Try again, or says it is unsupported
    withPermission {
      guard self.cameFromKeyboard else { return }  // the hand-off closed while iOS asked
      self.microphoneProblem = nil  // an earlier try's: a note may hold the microphone now
      if !self.recorder.running { self.openSession() }
      self.start()
    }
  }

  func start() {
    guard !noteUsesModel, state == .idle || state == .needsApp else { return }
    guard canDictate, !deletingModel else { return }  // nothing to transcribe with: the keyboard opens the app instead
    if !recorder.running { openSession() }
    guard recorder.running else { return }
    applyMicrophoneChoice()  // apply any choice saved while transcribing or before this recording (#248)
    guard recorder.running else { return }
    recording += 1
    requestId = defaults.string(forKey: DictationChannel.requestIdKey) ?? ""
    recorder.begin()
    language = Settings.shared.speechLanguage
    let language = language
    let saved = SavedRecording(language: language, in: history.audio)
    history.underWay.insert(saved.id)
    self.saved = saved
    let trace = SpeechTrace(storageLog(), keyboard: false)
    live = LiveTranscription(source: recorder, isReady: { [weak self] in self?.engineState == .ready }, trace: trace) { [engine] samples in
      try await engine.transcribe(samples, language: language) { trace?.decoded($0) }
    }
    liveCleanup = nil
    if Settings.shared.cleanupEnabled, cleanup != .dictionaryOnly {
      dictionary.reload()  // the keyboard may have added words since
      let cleaner = makeCleaner(cleanup)
      let cleanup = LiveCleanup(terms: dictionary.terms) { await cleaner.cleanReporting($0, terms: $1) }
      liveCleanup = cleanup
      live?.onPieces = { cleanup.offer(pieces: $0) }
      cleaner.prewarm(terms: cleanup.terms)
    }
    live?.start()
    defaults.set(now().timeIntervalSince1970, forKey: DictationChannel.listeningSinceKey)
    publish(.listening)
    levels = []
    meter?.invalidate()
    meter = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.sampleLevel() }
    }
  }

  // MARK: notes

  /// Notes share the installed model and recorder, but never post a keyboard result or write to History.
  func beginNote(language: String, interrupted: @escaping () -> Void) throws -> LiveTranscription {
    try reserveNoteModel()
    do { try recorder.warmUp() } catch {
      releaseNoteModel()
      throw NoteCapture.Error.microphoneUnavailable
    }
    cameFromKeyboard = false  // the keyboard's dictation is over, and its screen would hide the note's
    noteInterrupted = interrupted
    stopHeartbeat()
    recorder.begin()
    let live = LiveTranscription(source: recorder, isReady: { [weak self] in self?.engineState == .ready }) { [engine] in
      try await engine.transcribe($0, language: language)
    }
    live.start()
    return live
  }

  func reserveNoteModel() throws {
    guard !noteUsesModel, pendingTranscriptions == 0, resuming == nil, state == .idle || state == .needsApp else {
      throw NoteCapture.Error.busy
    }
    guard canDictate, !deletingModel else { throw NoteCapture.Error.modelUnavailable }
    noteUsesModel = true
  }

  func transcribeNoteRecording(_ samples: [Float], language: String) async throws -> String {
    guard await noteModelIsReady() else { throw NoteCapture.Error.modelUnavailable }
    return try await PieceTranscriber { [engine] in try await engine.transcribe($0, language: language) }.finish(samples).text
  }

  var noteLevel: Float { DictationChannel.meterLevel(rms: recorder.level) }

  func endNoteAudio() -> [Float] {
    let samples = recorder.end()
    noteInterrupted = nil
    recorder.coolDown()
    publishMicrophone()
    publish(.needsApp)
    return samples
  }

  func noteModelIsReady() async -> Bool {
    if engineState != .ready { await prepareModel(allowDownload: false) }
    return engineState == .ready
  }

  func releaseNoteModel() { noteUsesModel = false }

  func applyNoteDictionary(_ text: String) -> String {
    dictionary.reload()
    return dictionary.apply(to: text)
  }

  /// Appends the level for the keyboard's waveform, and saves the recording so far every few seconds.
  private func sampleLevel() {
    saved?.save(from: recorder)
    levels.append(DictationChannel.meterLevel(rms: recorder.level))
    if levels.count > DictationChannel.levelHistory { levels.removeFirst(levels.count - DictationChannel.levelHistory) }
    DictationChannel.writeLevels(levels)
  }

  private func stopMeter() {
    meter?.invalidate()
    meter = nil
    levels = []
    DictationChannel.writeLevels([])
  }

  func stop() {
    guard state == .listening, let saved else { return }
    self.saved = nil
    stopMeter()
    let stoppedAt = ContinuousClock.now
    live?.stopFeeding()
    liveCleanup?.stop()  // a segment still queued is cleaned with the tail, not sent while the tail is decoded
    let samples = recorder.end()
    if samples.count > Self.minimumSamples { saved.finish(samples) }
    if warmMinutes < 0 {
      // Request background execution time before deactivating audio so iOS does not suspend the app mid-decode.
      // If denied, keep the session alive until `finish()` delivers the text and cool down in its defer.
      beginFinishBackgroundTask()
      if backgroundTask != .invalid {
        recorder.coolDown()
        appliedMicrophoneChoice = nil
        publishMicrophone()
      }
    }
    // the keyboard's Cancel while recording moves the request on before Stop: that dictation is only kept in History,
    // so the keyboard is free for the next one at once, not after its transcription and cleanup (#378)
    let cancelled = (defaults.string(forKey: DictationChannel.requestIdKey) ?? "") != requestId
    if cancelled { publish(recorder.running ? .idle : .needsApp) }
    else { publish(.transcribing, progress: progressAtStop) }
    extendWarmth()
    let id = recording, request = requestId, live = live, language = language, liveCleanup = liveCleanup
    self.live = nil
    self.liveCleanup = nil
    pendingTranscriptions += 1
    let task = Task {
      await finish(samples, id: id, request: request, language: language, live: live, liveCleanup: liveCleanup, saved: saved, stoppedAt: stoppedAt)
      pendingTranscriptions -= 1
      if finishing?.id == id { finishing = nil }
      earlierFinishes.removeAll { $0.id == id }
      if pendingTranscriptions == 0 { endFinishBackgroundTask() }  // the last of several to finish
    }
    if let earlier = finishing { earlierFinishes.append(earlier) }
    finishing = (id, task, live, liveCleanup, saved)
  }

  private func abandon(_ f: Finish, keep: Bool) {
    f.task.cancel()
    f.live?.abandon()
    f.cleanup?.abandon()
    if keep { keepUnfinished(f.saved) } else { discard(f.saved) }
  }

  /// There is nothing to transcribe, or the user does not want it.
  private func discard(_ r: SavedRecording) {
    r.remove()
    history.underWay.remove(r.id)
  }

  /// It was not transcribed: it waits in History, which the app tries again whenever it comes forward.
  private func keepUnfinished(_ r: SavedRecording, because reason: String? = nil) {
    history.underWay.remove(r.id)
    history.takeKeyboardDictations()
    resumeErrors[r.id] = reason
  }

  /// The keyboard's Cancel after Done, or (`keep`) the session or the background time ending: the dictation being
  /// transcribed stops after the piece already in the model, and nothing it produces is typed. The keyboard is free at
  /// once. Cancelled, nothing of it is kept; otherwise its recording waits in History.
  func cancelTranscription(keep: Bool = false) {
    guard let f = finishing else { return }
    finishing = nil
    abandon(f, keep: keep)
    dictationLog.log("transcription cancelled")
    if f.id == recording {
      if warmMinutes < 0, recorder.running {
        recorder.coolDown()
        appliedMicrophoneChoice = nil
        publishMicrophone()
      }
      if !recorder.running { stopHeartbeat() }
      if earlierFinishes.isEmpty { endFinishBackgroundTask() }  // one cancelled while recording still needs the time
      if state == .transcribing || state == .cleaningUp {
        publish(recorder.running ? .idle : .needsApp)
        if state == .idle { applyMicrophoneChoice() }
      }
    }
  }

  private func beginFinishBackgroundTask() {
    endFinishBackgroundTask()
    // UIKit calls this on the main thread and expects the task ended before it returns, or it ends the app
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "v2t.finish") { [weak self] in
      MainActor.assumeIsolated {
        self?.backgroundTimeRanOut()
      }
    }
  }

  func backgroundTimeRanOut() {  // internal for tests
    cancelTranscription(keep: true)
    endFinishBackgroundTask()
  }

  private func endFinishBackgroundTask() {
    guard backgroundTask != .invalid else { return }
    let id = backgroundTask
    backgroundTask = .invalid
    UIApplication.shared.endBackgroundTask(id)
  }

  private func stopHeartbeat() {
    heartbeat?.invalidate()
    heartbeat = nil
    warmUntil = nil
    defaults.set(0, forKey: DictationChannel.heartbeatKey)
  }

  private func finish(
    _ samples: [Float], id: Int, request: String, language: String, live: LiveTranscription?, liveCleanup: LiveCleanup?,
    saved: SavedRecording, stoppedAt: ContinuousClock.Instant
  ) async {
    defer { liveCleanup?.abandon() }  // an early return (a stray tap, no text) leaves nothing cleaning
    // only the latest recording owns the state: a reset session may already be listening again
    defer {
      if id == recording {
        if warmMinutes < 0, recorder.running {
          recorder.coolDown()
          appliedMicrophoneChoice = nil
          publishMicrophone()
        }
        if !recorder.running { stopHeartbeat() }
        // a cancelled dictation left the state idle at Stop; the session cooled down since says so too
        if state == .transcribing || state == .cleaningUp || (state == .idle && !recorder.running) {
          publish(recorder.running ? .idle : .needsApp)
          if state == .idle { applyMicrophoneChoice() }
        }
        if earlierFinishes.isEmpty { endFinishBackgroundTask() }
      }
    }
    func failed(_ reason: String) {
      lastText = reason
      keepUnfinished(saved, because: reason)
      guard id == recording else { return }
      defaults.set(request, forKey: DictationChannel.failedIdKey)
      DictationChannel.post(DictationChannel.changed)
    }
    guard samples.count > Self.minimumSamples else { discard(saved); return }
    let waitStarted = ContinuousClock.now
    if let preparing {
      // a download or repair the user started (Download, Try again) is under way: wait for it, so the recording is
      // typed once it finishes
      await preparing.value
    } else if engineState != .ready {
      // load a model that is on the device, but never download one behind the user's back
      guard store.isOnDevice else { failed("Couldn't transcribe: the speech model is not on this \(recommendation.deviceName)."); return }
      await prepareModel(allowDownload: false)
    }
    guard !Task.isCancelled else { return }  // cancelled while the model loaded: nothing to decode
    guard engineState == .ready else { failed("Couldn't load the speech model."); return }
    if !(await engine.isLoaded(for: language)) {
      guard !Task.isCancelled else { return }
      if id == recording, state == .transcribing {
        publish(.transcribing, progress: .loading(since: now(), afterUpdate: false))
      }
      do { try await engine.prepareLanguage(language) } catch {
        if !Task.isCancelled { failed("Couldn't load the speech model.") }
        return
      }
    }
    guard !Task.isCancelled else { return }
    live?.trace?.waited(ContinuousClock.now - waitStarted)
    if id == recording, state == .transcribing { publish(.transcribing, progress: .transcribing(since: now())) }
    let decodeStarted = ContinuousClock.now
    do {
      let raw: String
      var pieces = 0
      if let live {
        let result = try await live.finish(samples, stoppedAt: stoppedAt)
        raw = result.text
        pieces = result.report.piecesWhileRecording
      } else {
        raw = try await engine.transcribe(samples, language: language)
      }
      let speech = ContinuousClock.now - decodeStarted
      var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !Task.isCancelled else { return }
      guard !text.isEmpty else { discard(saved); return }
      let heard = text
      dictionary.reload()  // the keyboard may have added words since
      var cleanup: Duration?
      var cleanedWhileRecording: Int?
      if Settings.shared.cleanupEnabled, self.cleanup != .dictionaryOnly {
        // only from .transcribing: a session cooled down meanwhile (.needsApp) or a newer recording keeps its state
        if id == recording, state == .transcribing { publish(.cleaningUp) }
        let t0 = ContinuousClock.now
        if let liveCleanup {
          // the settled sentences were cleaned while recording: only the rest is cleaned now
          let result = await liveCleanup.finish(text, terms: dictionary.terms)
          text = result.text
          cleanedWhileRecording = result.cleanedWhileRecording
        } else {
          text = await makeCleaner(self.cleanup).clean(text, terms: dictionary.terms)
        }
        cleanup = ContinuousClock.now - t0
      }
      text = dictionary.apply(to: text)
      guard !Task.isCancelled else { return }  // cancelled during cleanup: neither typed nor kept
      lastText = text
      // the text goes to the keyboard first; History is written after, so its time is not in the wait
      if id == recording {  // otherwise kept in History, but not typed into whatever field is open now
        defaults.set(text, forKey: DictationChannel.resultKey)
        defaults.set(request, forKey: DictationChannel.resultIdKey)
        DictationChannel.post(DictationChannel.changed)
      }
      let timings = DictationTimings(
        audio: Double(samples.count) / 16_000, speech: speech.seconds, cleanup: cleanup?.seconds,
        total: (ContinuousClock.now - stoppedAt).seconds, piecesWhileRecording: pieces, cleanedWhileRecording: cleanedWhileRecording)
      try? history.add(Dictation(id: saved.id, text: text, heard: text == heard ? nil : heard, date: Date(), language: language, timings: timings),
                       recording: saved.name)
      history.underWay.remove(saved.id)
      dictationLog.log("text ready \(timings.summary, privacy: .public)")
    } catch {
      guard !Task.isCancelled else { return }  // the user ended it: not an error to show
      failed("Couldn't transcribe: \(error.localizedDescription)")
    }
  }

  // MARK: unfinished dictations

  /// Transcribes History's unfinished dictations (#273), the recordings the keyboard or the app kept but did not
  /// transcribe (iOS ended it mid-dictation, or the model failed), one at a time; once at a time.
  /// `first`: the card's Transcribe, which starts with that dictation and does not wait for the keyboard's mark to lapse.
  func transcribeUnfinished(first: Dictation.ID? = nil) {
    let now = first != nil
    if resumeTask != nil {
      guard now, resuming == nil else { return }  // already transcribing: nothing to hurry
      resumeTask?.cancel()  // only waiting for the keyboard
    }
    resumes += 1
    let run = resumes
    resumeTask = Task {
      // the keyboard may still be finishing one, or iOS suspended it holding the model: look again until its mark lapses
      while await resumeUnfinished(first: first) == .keyboardBusy, !Task.isCancelled { try? await Task.sleep(for: .seconds(5)) }
      if resumes == run { resumeTask = nil }
    }
  }
  private var resumes = 0

  enum Resume { case done, stopped, keyboardBusy }

  /// Each unfinished dictation is transcribed offline as one recorded in the app would be after Done: in pieces, then
  /// cleanup when it is on, then the dictionary. Its finished entry keeps its place and date in History, and its
  /// recording is deleted. One whose recording is gone (the keyboard found it silent) leaves History; one that fails
  /// keeps its recording and its error, and the rest are still tried. Stops while a running keyboard holds the model for
  /// a dictation (it may be finishing this one; `first`, the user's tap, does not wait for it) or a dictation runs here.
  @discardableResult
  func resumeUnfinished(first: Dictation.ID? = nil) async -> Resume {  // internal for tests
    let waiting = history.items.filter(\.isUnfinished).map(\.id)
    for id in waiting.filter({ $0 == first }) + waiting.filter({ $0 != first }) {
      // read again: the keyboard may have finished it, or the user deleted it, while an earlier one was transcribed
      guard let d = history.items.first(where: { $0.id == id }), let name = d.audio else { continue }
      if id != first, DictationChannel.keyboardIsLoading(defaults, now: now(), within: DictationChannel.keyboardAliveTimeout) { return .keyboardBusy }
      guard state == .idle || state == .needsApp, !deletingModel, !noteUsesModel else { return .stopped }
      guard let samples = UnfinishedAudio.read(name, in: history.audio) else { dropUnfinished(id); continue }
      guard modelOnDevice, recommendation.tier != .notSupported else { resumeErrors[d.id] = "Download the speech model to transcribe it."; return .stopped }
      let trace = SpeechTrace(storageLog(), keyboard: false)
      let waitStarted = ContinuousClock.now
      resumeProgress = progressAtStop
      resuming = d.id
      defer { resuming = nil; resumeProgress = nil }
      if engineState != .ready { await prepareModel(allowDownload: false) }
      guard engineState == .ready else { resumeErrors[d.id] = "Couldn't load the speech model."; return .stopped }
      if !(await engine.isLoaded(for: d.language)) {
        resumeProgress = .loading(since: now(), afterUpdate: false)
        do { try await engine.prepareLanguage(d.language) } catch {
          resumeErrors[d.id] = "Couldn't load the speech model."
          return .stopped
        }
      }
      trace?.waited(ContinuousClock.now - waitStarted)
      resumeErrors[d.id] = nil
      resumeProgress = .transcribing(since: now())
      let started = ContinuousClock.now
      do {
        let language = d.language
        let raw = try await PieceTranscriber { [engine] samples in
          try await engine.transcribe(samples, language: language) { trace?.decoded($0) }
        }.finish(samples).text
        let speech = ContinuousClock.now - started
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { dropUnfinished(id); continue }
        let heard = text
        dictionary.reload()
        var cleanup: Duration?
        if Settings.shared.cleanupEnabled, self.cleanup != .dictionaryOnly {
          let t0 = ContinuousClock.now
          text = await makeCleaner(self.cleanup).clean(text, terms: dictionary.terms)
          cleanup = ContinuousClock.now - t0
        }
        text = dictionary.apply(to: text)
        let timings = DictationTimings(audio: Double(samples.count) / 16_000, speech: speech.seconds, cleanup: cleanup?.seconds,
                                       total: (ContinuousClock.now - started).seconds)
        try history.finish(Dictation(id: d.id, text: text, heard: text == heard ? nil : heard, date: d.date, language: language, timings: timings))
        dictationLog.log("unfinished dictation transcribed \(timings.summary, privacy: .public)")
      } catch {
        resumeErrors[d.id] = "Couldn't transcribe: \(error.localizedDescription)"
      }
    }
    return .done
  }

  /// Removes an unfinished dictation with nothing to transcribe, unless its text reached History meanwhile.
  private func dropUnfinished(_ id: Dictation.ID) {
    if history.items.first(where: { $0.id == id })?.isUnfinished == true { try? history.delete(id) }
  }

  private func publish(_ s: DictationState, progress: DictationProgress? = nil) {
    self.progress = progress
    DictationProgress.write(progress, request: requestId, to: defaults)
    state = s
    defaults.set(s.rawValue, forKey: DictationChannel.stateKey)
    DictationChannel.post(DictationChannel.changed)
  }
}

private final class NotificationObserver {
  private let token: NSObjectProtocol
  init(_ name: Notification.Name, handler: @escaping @Sendable (Notification) -> Void) {
    token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main, using: handler)
  }
  deinit {
    NotificationCenter.default.removeObserver(token)
  }
}
