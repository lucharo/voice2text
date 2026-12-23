import Darwin
import Foundation
import V2TSpeech

/// The speech model as the keyboard holds it (#243): loaded once per keyboard process, in the background when the
/// keyboard appears, and kept, so a later mic tap finds it ready. A dictation that ends before the load does waits
/// for it. Loading only ever reads the files the app downloaded; it never downloads.
@MainActor final class SpeechLoader {
  let model: any SpeechModel
  /// Which model that is, to notice the user picking another one while this keyboard process still holds it.
  let speech: SpeechEngine.Model
  private let language: () -> String
  private var loading: Task<Void, Error>?
  private(set) var isReady = false
  private(set) var failed = false
  /// How long the load took, for the debug log; nil until it ends.
  private(set) var loadSeconds: Double?

  private let defaults: UserDefaults
  /// How often a held mark is written again, well inside `DictationChannel.keyboardLoadTimeout`, so a dictation or
  /// load of any length keeps Delete waiting while a keyboard that ended mid-use stops refreshing and goes stale.
  private let markRefresh: TimeInterval

  init(model: any SpeechModel, speech: SpeechEngine.Model = .nemotron, language: @escaping () -> String = { Settings.shared.speechLanguage },
       defaults: UserDefaults = Settings.shared.defaults, markRefresh: TimeInterval = 30) {
    self.model = model
    self.speech = speech
    self.language = language
    self.defaults = defaults
    self.markRefresh = markRefresh
  }

  /// Starts loading, once; a load that failed is not tried again in this process (damaged files fail offline, and
  /// only the app's Try again may repair them).
  func preload() {
    guard loading == nil else { return }
    let model = model, language = language(), defaults = defaults
    let started = ContinuousClock.now
    // the app is deleting the model (it marks it missing first): no load from files about to go
    if defaults.bool(forKey: DictationChannel.modelMissingKey) {
      failed = true
      loading = Task { throw SpeechEngine.EngineError.notReady }
      return
    }
    // while this reads the model's files, the app's Delete waits (DictationService.deleteModel)
    beginReading()
    loading = Task { [weak self] in
      defer { self?.endReading() }
      do {
        try await model.prepare(language: language, allowDownload: false) { _ in }
        self?.isReady = true
        self?.loadSeconds = (ContinuousClock.now - started).seconds
      } catch {
        self?.failed = true
        throw error
      }
    }
  }

  /// Loads and transcriptions under way that may read the model's files: a transcription reloads them when the speech
  /// language changed. While any runs, the App Group holds `keyboardLoadingKey`, so the app's Delete waits.
  private var reading = 0
  private var refresh: Timer?

  func beginReading() {
    reading += 1
    markNow()
    guard refresh == nil else { return }
    refresh = Timer.scheduledTimer(withTimeInterval: markRefresh, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.markNow() }
    }
  }

  func endReading() {
    reading = max(0, reading - 1)
    guard reading == 0 else { return }
    refresh?.invalidate()
    refresh = nil
    defaults.removeObject(forKey: DictationChannel.keyboardLoadingKey)
  }

  /// Whether to go on with this loader when the user has picked `model`: it holds that model, or still loads or
  /// transcribes. Replaced in the middle, it would clear the mark the next loader's reads need, and its dictation's
  /// text would be lost; the keyboard's next opening picks the new model up.
  func serves(_ model: SpeechEngine.Model) -> Bool { speech == model || reading > 0 }

  private func markNow() { defaults.set(Date().timeIntervalSince1970, forKey: DictationChannel.keyboardLoadingKey) }

  /// Returns once the model is loaded, starting the load if it has not started.
  func ready() async throws {
    preload()
    try await loading?.value
  }

  /// The models a keyboard loads: int8 Core ML on the Neural Engine, which keeps their weights outside the keyboard's
  /// memory. Nemotron inside a keyboard on an iPhone 16 Pro: 54 MB footprint after loading, 154 MB still available.
  /// Cohere Nano added 12 to 49 MB to an app's footprint on the same phone (five loads); inside a keyboard its memory is
  /// not measured yet, and the debug log's `local-dictation` line gives it. Parakeet devices keep opening the app.
  static func runs(_ speech: SpeechEngine.Model) -> Bool { speech == .nemotron || speech == .cohereNano }

  /// The model the app uses now, when the keyboard can load it too.
  static func picked(defaults: UserDefaults = Settings.shared.defaults) -> SpeechEngine.Model? {
    SpeechEngine.Model(rawValue: defaults.string(forKey: DictationChannel.speechModelKey) ?? "").flatMap { runs($0) ? $0 : nil }
  }

  /// The keyboard's loader for the model the app downloaded, or nil when the keyboard should leave dictation to the
  /// app: no App Group, the model's files incomplete, or a model the keyboard does not load.
  static func forThisDevice(defaults: UserDefaults = Settings.shared.defaults) -> SpeechLoader? {
    guard let speech = picked(defaults: defaults), let models = SpeechEngine.modelsDirectory(appGroup: Settings.group),
          SpeechEngine.isComplete(speech)(SpeechEngine.modelFolder(for: speech, in: models)) else { return nil }
    return SpeechLoader(model: SpeechEngine(speech: speech, modelsDirectory: models), speech: speech)
  }

  /// Memory the system still lets this process use, in MB: a keyboard over its limit is ended at once.
  static var availableMB: Int { Int(os_proc_available_memory() / 1_048_576) }
  /// Nemotron's load added 32 MB to the keyboard's footprint; leave as much again spare.
  static let neededMB = 64

  /// Room to load the model. `os_proc_available_memory` answers 0 where the process has no memory limit (the
  /// Simulator, an app run from Xcode's debugger); a keyboard on a phone always has one.
  static var hasRoom: Bool { availableMB == 0 || availableMB >= neededMB }
}

/// One dictation's hold on the model's files, from the mic tap to its end, released once: pieces decoded while
/// recording and the last one after Done may each reload the model (a speech language change), so the app's Delete
/// waits for the whole dictation (`SpeechLoader.beginReading`).
@MainActor final class ReadingHold {
  private var speech: SpeechLoader?
  init(_ speech: SpeechLoader) {
    speech.beginReading()
    self.speech = speech
  }
  func release() {
    speech?.endReading()
    speech = nil
  }
}

/// One dictation recorded and transcribed inside the keyboard, with no warm session in the app (#243): what
/// `DictationService` does for the warm path, on the keyboard's own microphone (`WebAudioCapture`) and its own copy of
/// the speech model. The same pieces while recording, Apple Intelligence cleanup when it is on and available, then
/// spelled-out acronyms and the dictionary's replacements; the text goes to the field, and to History through the
/// App Group (`KeyboardDictationInbox`). Each recording is kept in the App Group (`UnfinishedAudio`) with an unfinished
/// History entry before it is transcribed, so a keyboard iOS ends meanwhile loses nothing: the app transcribes it (#273).
@MainActor final class LocalDictation {
  private let source: AudioSource
  private let speech: SpeechLoader
  private let dictionary: PersonalDictionary
  /// The cleanup to run, read at each start; nil when cleanup is off or Apple Intelligence is unavailable.
  private let cleaner: @MainActor () -> Cleaner?
  private let inbox: URL?
  /// Where recordings wait until their text is in History (`UnfinishedAudio`).
  private let audio: URL?
  private let language: @MainActor () -> String
  private let microphoneChoice: @MainActor () -> MicrophoneChoice
  /// The choice this recording is capturing from, so reselecting the same choice never restarts capture (#248).
  private var activeChoice: MicrophoneChoice?

  private(set) var state: DictationState = .idle { didSet { if state != oldValue { onState?(state) } } }
  var onState: ((DictationState) -> Void)?
  /// The finished text, once, for the field the user was in when they stopped.
  var onText: ((String) -> Void)?
  /// The dictation ended with nothing to type (silence, or a stray tap): its report is ready for the debug log.
  var onNothingTyped: (() -> Void)?
  /// The transcription failed after Done (the model did not load); the recording is lost, so the user is told.
  var onError: ((String) -> Void)?
  /// The microphone levels while listening, newest last, each 0...1, as the app writes them for the warm path.
  private(set) var levels: [Float] = []
  /// Timings of the last dictation, for the keyboard's debug log, until taken.
  private var report: Report?
  func takeReport() -> Report? { defer { report = nil }; return report }

  private var live: LiveTranscription?
  private var liveCleanup: LiveCleanup?
  private var meter: Timer?
  private var finishing: Task<Void, Never>?
  /// The stopped dictation's transcriber and cleanup, so Cancel stops their queued work too (cancelling the task
  /// alone leaves pieces decoding).
  private var finishingParts: (live: LiveTranscription?, cleanup: LiveCleanup?)?
  /// The current recording's hold on the model's files; Done hands it to the transcription that follows.
  private var hold: ReadingHold?
  /// Counts dictations: a transcription that ends after Cancel or a newer start types nothing.
  private var generation = 0
  private var currentLanguage = ""
  private var startedAt = ContinuousClock.now
  /// The microphone is recording for the current dictation: end() has not been called on it yet.
  private var sourceOpen = false
  /// The stopped dictation's unfinished History entry and its recording, removed if the user cancels it.
  private var kept: Kept?
  struct Kept { var id: UUID; var audio: String }

  struct Report: Equatable {
    /// The text typed; false when the model heard nothing (or the dictation was a stray tap), so nothing was typed.
    var typed = true
    /// The loudest sample of the recording, 0...1: near 0 means the microphone gave silence.
    var peak: Float = 0
    var audio: Double
    /// From Done to the text.
    var total: Double
    /// Part of `total` spent waiting for the model to finish loading.
    var loadWait: Double
    var cleanup: Double?
  }

  /// Audio still on its way from the web view when Done is tapped: taken with the rest before it stops.
  static let tail: Duration = .milliseconds(150)

  init(source: AudioSource, speech: SpeechLoader, dictionary: PersonalDictionary = PersonalDictionary(), cleaner: @escaping @MainActor () -> Cleaner?,
       inbox: URL? = KeyboardDictationInbox.file, audio: URL? = UnfinishedAudio.directory,
       language: @escaping @MainActor () -> String = { Settings.shared.speechLanguage },
       microphoneChoice: @escaping @MainActor () -> MicrophoneChoice = { Settings.shared.microphoneChoice }) {
    self.source = source
    self.speech = speech
    self.dictionary = dictionary
    self.cleaner = cleaner
    self.inbox = inbox
    self.audio = audio
    self.language = language
    self.microphoneChoice = microphoneChoice
  }

  var isActive: Bool { state != .idle }

  /// False once the model failed to load in this keyboard: a recording could never be transcribed, so the mic key
  /// opens the app (which offers Try again) instead.
  var canRecord: Bool { !speech.failed }

  /// The microphone recording now, for the recording panel.
  var microphone: Microphone? { state == .listening ? source.microphone : nil }

  /// Switches the active microphone mid-dictation while keeping the audio already recorded (#248).
  func switchMicrophone(to choice: MicrophoneChoice) {
    guard state == .listening, sourceOpen, choice != activeChoice else { return }
    activeChoice = choice
    try? source.switchMicrophone(to: choice)
  }

  func start() {
    guard state == .idle, canRecord else { return }
    generation += 1
    currentLanguage = language()
    activeChoice = microphoneChoice()
    startedAt = .now
    speech.preload()
    hold = ReadingHold(speech)
    source.begin()
    sourceOpen = true
    let language = currentLanguage, model = speech.model, speech = speech
    live = LiveTranscription(source: source, isReady: { speech.isReady }) { try await model.transcribe($0, language: language) }
    liveCleanup = nil
    if let cleaner = cleaner() {
      dictionary.reload()
      let cleanup = LiveCleanup(terms: dictionary.terms) { await cleaner.cleanReporting($0, terms: $1) }
      liveCleanup = cleanup
      live?.onPieces = { cleanup.offer(pieces: $0) }
    }
    live?.start()
    levels = []
    state = .listening
    meter = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.sampleLevel() }
    }
  }

  private func sampleLevel() {
    levels.append(DictationChannel.meterLevel(rms: source.level))
    if levels.count > DictationChannel.levelHistory { levels.removeFirst(levels.count - DictationChannel.levelHistory) }
  }

  private func stopMeter() {
    meter?.invalidate()
    meter = nil
    levels = []
  }

  /// Done: transcribes what was recorded and types it.
  func stop() { end(tail: Self.tail) }

  /// The keyboard closed while listening (an app switch, the keyboard swiped away, #273): what was recorded is kept and
  /// transcribed as after Done. The recording is taken and written to the App Group at once, with no tail to wait for:
  /// the web view that records goes with the keyboard, and iOS may end a closed keyboard at any moment.
  func keyboardClosed() {
    dictationLog.log("keyboard closed while listening: keeping the recording")
    end(tail: nil)
  }

  private func end(tail: Duration?) {
    guard state == .listening else { return }
    stopMeter()
    let stoppedAt = ContinuousClock.now
    state = .transcribing
    let id = generation, live = live, liveCleanup = liveCleanup, language = currentLanguage, held = stoppedAt - startedAt
    self.live = nil
    self.liveCleanup = nil
    finishingParts = (live, liveCleanup)
    let hold = hold
    self.hold = nil
    // the recording, ended and kept before anything is transcribed
    func take() -> [Float] {
      live?.stopFeeding()
      liveCleanup?.stop()
      let samples = source.end()
      sourceOpen = false
      keep(samples, language: language)
      return samples
    }
    let now = tail == nil ? take() : nil
    finishing = Task {
      defer { hold?.release() }  // however this ends: text, nothing, an error or Cancel
      if let tail {
        try? await Task.sleep(for: tail)
        // cancelled during the tail (and maybe a new dictation begun): the microphone is the new one's now
        guard id == generation, !Task.isCancelled else { live?.abandon(); liveCleanup?.abandon(); return }
      }
      let samples = now ?? take()
      await finish(samples, id: id, live: live, liveCleanup: liveCleanup, language: language, stoppedAt: stoppedAt, held: held)
      if id == generation { finishing = nil; finishingParts = nil; kept = nil; state = .idle }
    }
  }

  /// Writes the recording and its unfinished History entry before it is transcribed. Not for a stray tap.
  private func keep(_ samples: [Float], language: String) {
    kept = nil
    guard samples.count > 16_000 / 4 else { dictationLog.log("recording too short to keep: \(samples.count, privacy: .public) samples"); return }
    let entry = UUID()
    guard let name = UnfinishedAudio.write(samples, id: entry, language: language, in: audio) else { dictationLog.error("recording not kept"); return }
    // not announced: an app in front takes it only once finished, or at its next launch if the keyboard is ended first;
    // without the entry the app still finds the recording by its name
    if !KeyboardDictationInbox.append(Dictation(id: entry, text: "", date: Date(), language: language, audio: name), to: inbox, announce: false) {
      dictationLog.error("unfinished entry not written: the app finds the recording by itself")
    }
    dictationLog.log("recording kept until transcribed: \(Double(samples.count) / 16_000, privacy: .public) s")
    kept = Kept(id: entry, audio: name)
  }

  /// The kept recording and its entry, once its text is in History or there is nothing to keep (silence, Cancel).
  private func discard(_ k: Kept?, entry: Bool = true) {
    guard let k else { return }
    if entry { KeyboardDictationInbox.remove([k.id], from: inbox) }
    UnfinishedAudio.remove(k.audio, in: audio)
  }

  /// Cancel: nothing recorded is kept or typed.
  func cancel() {
    guard state != .idle else { return }
    generation += 1
    discard(kept)
    kept = nil
    stopMeter()
    if sourceOpen { _ = source.end(); sourceOpen = false }  // listening, or Done's tail not yet taken
    hold?.release()  // while listening; after Done the cancelled transcription releases its own
    hold = nil
    live?.abandon()
    liveCleanup?.abandon()
    live = nil
    liveCleanup = nil
    finishing?.cancel()
    finishing = nil
    finishingParts?.live?.abandon()
    finishingParts?.cleanup?.abandon()
    finishingParts = nil
    state = .idle
  }

  /// The microphone stopped mid-recording (a call, Siri): what was recorded is transcribed, as after Done.
  func microphoneStopped() { stop() }

  /// Shown when the mic key was held a while but the microphone gave no audio before Done (WebKit can take up to about
  /// 0.7 s to start): what was said is gone, so the user is told rather than seeing nothing happen.
  static let noAudioMessage = "The microphone didn't start in time, so nothing was recorded. Try again."
  /// Shown when a recording could not be transcribed in the keyboard: it waits in History for the app.
  static let keptMessage = "Couldn't transcribe here: open v2t to transcribe it from History."
  /// A recording held at least this long is not a stray tap.
  static let strayTap: Duration = .seconds(1)

  private func finish(_ samples: [Float], id: Int, live: LiveTranscription?, liveCleanup: LiveCleanup?, language: String,
                      stoppedAt: ContinuousClock.Instant, held: Duration) async {
    defer { liveCleanup?.abandon() }
    let kept = kept
    let audio = Double(samples.count) / 16_000
    let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
    func nothingTyped(_ loadWait: Double = 0) {
      report = Report(typed: false, peak: peak, audio: audio, total: (ContinuousClock.now - stoppedAt).seconds, loadWait: loadWait)
      onNothingTyped?()
    }
    guard samples.count > 16_000 / 4 else {  // under a quarter second of audio
      live?.abandon()
      nothingTyped()
      // held a while yet almost nothing came: the microphone was late, not a stray tap
      if held >= Self.strayTap, id == generation { onError?(Self.noAudioMessage) }
      return
    }
    let waitStarted = ContinuousClock.now
    do {
      try await speech.ready()
    } catch {
      live?.abandon()
      // the recording stays in History, unfinished, for the app to transcribe
      if id == generation { onError?(kept == nil ? "Couldn't load the speech model: open v2t to check it." : Self.keptMessage) }
      return
    }
    let loadWait = (ContinuousClock.now - waitStarted).seconds
    guard id == generation, !Task.isCancelled else { live?.abandon(); return }
    do {
      let raw: String
      var pieces = 0
      if let live {
        let result = try await live.finish(samples, stoppedAt: stoppedAt)
        raw = result.text
        pieces = result.report.piecesWhileRecording
      } else {
        raw = try await speech.model.transcribe(samples, language: language)
      }
      let speechTime = ContinuousClock.now - stoppedAt
      var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard id == generation, !Task.isCancelled else { return }
      guard !text.isEmpty else { discard(kept); nothingTyped(loadWait); return }
      let heard = text
      dictionary.reload()  // the app or this keyboard may have added words since
      var cleanup: Double?
      var cleanedWhileRecording: Int?
      if let liveCleanup {
        state = .cleaningUp
        let t0 = ContinuousClock.now
        let result = await liveCleanup.finish(text, terms: dictionary.terms)
        text = result.text
        cleanedWhileRecording = result.cleanedWhileRecording
        cleanup = (ContinuousClock.now - t0).seconds
      }
      text = dictionary.applyReplacements(SpelledAcronyms.join(text))
      guard id == generation, !Task.isCancelled else { return }
      let total = (ContinuousClock.now - stoppedAt).seconds
      report = Report(peak: peak, audio: audio, total: total, loadWait: loadWait, cleanup: cleanup)
      // History first: the keyboard may have closed, and the text is kept even when no field can take it
      let timings = DictationTimings(audio: audio, speech: speechTime.seconds, cleanup: cleanup, total: total,
                                     piecesWhileRecording: pieces, cleanedWhileRecording: cleanedWhileRecording)
      // the finished entry replaces the unfinished one (same id); only once it is written is the recording deleted
      if KeyboardDictationInbox.append(Dictation(id: kept?.id ?? UUID(), text: text, heard: text == heard ? nil : heard, date: Date(),
                                                 language: language, timings: timings), to: inbox) {
        discard(kept, entry: false)
      }
      onText?(text)
    } catch {
      guard id == generation, !Task.isCancelled else { return }
      onError?(kept == nil ? "Couldn't transcribe: \(error.localizedDescription)" : Self.keptMessage)
    }
  }
}

extension Duration {
  var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
