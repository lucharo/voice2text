import Foundation
import V2TCleanup
import V2TCore
import V2TPieces
import V2TStore

/// Does what the keys ask: records, transcribes while it records, cleans, pastes, and says all along what it is doing
/// (`start_recording` to `_deliver` in v2t/app.py).
///
/// What was said is never lost: a dictation that could not be written or pasted is in the history with the reason, and its
/// audio among the kept recordings.
public final class Recorder: @unchecked Sendable {  // what changes is touched on `queue` only
  enum State: String { case idle, recording, transcribing, cleaning, delivering, cancelled, error, stopping }

  private let queue = DispatchQueue(label: "v2t.recorder", qos: .userInteractive)
  private let microphone: any AudioInput, live: LiveStatus
  let desktop: any Desktop
  let reloadable: Bool
  private let keys: @Sendable () -> (any HotkeySource)?
  let folder: StoreFolder, history: History, recordings: Recordings

  private var equipment: Equipment, isLoading = (speech: false, cleaner: false)
  private var loads: SpeechLoads
  private var firstSinceUpdate = false
  private(set) var wake: WakeListener!
  private var waking = WakeListener.State.off
  private var take: Take? {
    didSet {
      wake.rest(take != nil)
      if take == nil { inUse = nil }
    }
  }
  private var writing: Task<Void, Never>?
  /// What `take` is written with, whatever the settings say since.
  private var inUse: Equipment?
  private var cancelled: Take?
  private var isStopping = false, hasStopped = false, whenDone: [@Sendable () -> Void] = []
  /// Until then the second tap of two may come.
  private var tapEnds = DispatchTime.now()
  private var state = State.idle, problem = "", warning = "", partial = "", notice = "", hasOpenedSettings = false
  private var checksWithoutKeys = 0
  /// What a crash cut off, until the speech model is there to write it.
  private var cutOff: [URL], recovering: Task<Void, Never>?

  /// `ownMicrophone` is the Mac's own, to listen for the wake phrase with. `keys` are asked for while v2t runs.
  public init(
    _ equipment: Equipment, in folder: StoreFolder, version: String, microphone: any AudioInput, ownMicrophone: any AudioInput,
    desktop: any Desktop, reloadable: Bool = true, keys: @escaping @Sendable () -> (any HotkeySource)?
  ) {
    self.reloadable = reloadable
    (self.equipment, self.folder, self.microphone, self.desktop, self.keys) = (equipment, folder, microphone, desktop, keys)
    history = History(in: folder, version: version)
    loads = SpeechLoads(folder: folder, version: version)
    recordings = Recordings(in: folder)
    cutOff = Unfinished.left(in: folder)
    live = LiveStatus(in: folder)
    warning = equipment.notice
    wake = WakeListener(ownMicrophone, isInCall: { desktop.isInCall() }, begin: { keys()?.wake() ?? false }) { [weak self] state in
      guard let self else { return }
      queue.async {
        self.waking = state
        self.publish(self.state, self.problem)
      }
    }
    use(equipment)
  }

  /// Dictation `id` is over; false where it was cancelled, and then nothing may be pasted.
  func isOver(_ id: Int) -> Bool { keys()?.end(id) ?? false }

  /// Keeps a dictation's audio as the settings are now, not as when it began: turned off meanwhile, none may be left.
  func keep(_ samples: [Float], from date: Date) throws -> URL? {
    try queue.sync { try recordings.keep(samples, from: date, count: equipment.settings.recordingsKept) }
  }

  /// Names a kept recording after its history row, unless it was deleted since.
  func name(_ file: URL, after row: Int64) throws {
    try queue.sync { if FileManager.default.fileExists(atPath: file.path) { try recordings.name(file, after: row) } }
  }

  /// Call it now and then.
  func keepOn() { wake.keepOn() }

  /// Other settings or models, from the next dictation on. One released before they have loaded waits for them.
  public func use(_ equipment: Equipment) { change { _, _ in equipment } }

  /// The same, made from what is used now and the task that still writes with it: when that ends, its models are free.
  func change(_ make: @escaping @Sendable (Equipment, Task<Void, Never>?) -> Equipment) {
    queue.async { [self] in
      let old = equipment
      equipment = make(old, writing)
      if equipment.notice != old.notice { warning = equipment.notice }
      if equipment.settings.recordingsKept == 0 { recordings.deleteAll() }  // now, not at the next dictation
      // one replaced before any dictation used it need not load any more
      if old.speech != equipment.speech, old.speech != inUse?.speech { old.speech.cancel() }
      if old.cleaner != equipment.cleaner, old.cleaner != inUse?.cleaner { old.cleaner?.cancel() }
      // each waits with its own model only: a replaced one must be free before the next is loaded
      let speech = equipment.speech, cleaner = equipment.cleaner, settings = equipment.settings
      isLoading = (true, cleaner != nil)
      wake.listen(for: settings.wakeEnabled && !isStopping ? settings.wakePhrase : nil, with: speech)
      Task {
        let problem = await speech.problem
        queue.async { [self] in
          guard equipment.speech == speech else { return }
          (isLoading.speech, equipment.speechFailed) = (false, problem != nil)
          loaded(problem.map { "The speech model did not load: \($0)" })
          if problem == nil {
            loads.loaded(equipment.speechID)
            recover()
          }
        }
      }
      Task {
        let problem = await cleaner?.problem
        queue.async { [self] in
          guard equipment.cleaner == cleaner else { return }
          (isLoading.cleaner, equipment.cleanerFailed) = (false, problem != nil)
          loaded(problem.map { "The cleanup model did not load: \($0)" })
        }
      }
      publish(state == .error ? .idle : state)
    }
  }

  private func loaded(_ problem: String?) {
    if let problem, state == .idle || self.problem == Self.noKeys { return publish(.error, problem) }
    publish(state, self.problem)  // which no longer says it loads
  }

  /// The state while `take` waits for one of its own models to load.
  private var loadingState: String? {
    guard state == .transcribing, let take, let inUse else { return nil }
    if take.facts.speechReadyAt == nil { return "loading-stt" }
    if take.facts.waitingForCleanup, isLoading.cleaner, inUse.cleaner == equipment.cleaner { return "loading-cleanup" }
    return nil
  }

  /// Does `action` once nothing is recorded, written or can come back. From then on nothing is recorded.
  func whenDone(_ action: @escaping @Sendable () -> Void) {
    queue.async { [self] in
      whenDone.append(action)
      checkDone()
    }
  }

  private func checkDone() {
    guard !whenDone.isEmpty, state == .idle || state == .error, take == nil, cancelled == nil, .now() >= tapEnds else { return }
    isStopping = true
    for action in whenDone { action() }
    whenDone = []
  }

  /// Says why a setting did not take.
  func report(_ problem: String) {
    queue.async { [self] in
      warning = problem
      if state == .idle { publish(.idle) }
    }
  }

  /// Whether keys reached v2t at this check, one a second. Says so once where they stay away: v2t would look ready while
  /// no key does anything (`_keep_hotkey_on` in v2t/app.py).
  func hotkey(isOn: Bool) {
    queue.async { [self] in
      let wasGone = checksWithoutKeys >= Self.keysAreGone
      checksWithoutKeys = isOn ? 0 : checksWithoutKeys + 1
      if isOn {
        if wasGone, state == .error, problem == Self.noKeys { publish(.idle) }  // another error stays
      } else if checksWithoutKeys >= Self.keysAreGone {
        if !wasGone {
          log("The hotkey listener does not stay on. \(Self.noKeys)")
          desktop.notify("v2t: the hotkey does not work", Self.noKeys)
        }
        if state == .idle { publish(.error, Self.noKeys) }
      }
    }
  }
  private static let keysAreGone = 5
  private static let noKeys = """
    macOS lets no key through to v2t. Quit v2t and open it again; if that does not help, turn it off and on under System \
    Settings, Privacy & Security, Accessibility.
    """

  /// The end: what is being recorded is dropped, what was released is still pasted.
  func finish() async {
    let last = await withCheckedContinuation { done in
      queue.async { [self] in
        isStopping = true
        wake.listen(for: nil, with: nil)
        if let take, !take.isFinished {
          take.input.stop(keepOpenFor: 0)
          writing?.cancel()
          take.finish(isCancelled: true)
          take.removeFile()
          (self.take, writing) = (nil, nil)
        }
        publish(state)
        done.resume(returning: writing?.isCancelled == true ? nil : writing)  // that may wait for a model to load
      }
    }
    await last?.value
    await queue.sync { recovering }?.value
    desktop.resumeMusic()
    desktop.settle()
    queue.sync {
      hasStopped = true
      live.clear()
    }
  }

  public func perform(_ command: DictationCommand) {
    queue.async { [self] in
      switch command {
      case .open(let id): open(id)
      case .show: show()
      case .drop(let isTap):
        microphone.stop(keepOpenFor: isTap ? DictationKeys.doubleTap : 0)
        take = nil
        if isTap {
          tapEnds = .now() + DictationKeys.doubleTap
          queue.asyncAfter(deadline: tapEnds) { [self] in checkDone() }
        }
        checkDone()
      case .handsFree(let id):
        if take?.id != id { open(id) }
        take?.note { $0.isHandsFree = true }
        show()
      case .wake(let id):
        open(id, phrase: wake.heard)
        take?.note { $0.isHandsFree = true }
        show()
      case .stop: stop()
      case .cancel: cancel()
      case .undo(let id):
        let earlier = cancelled
        cancelled = nil
        open(id, after: earlier)
        take?.note { $0.isHandsFree = true }
        show()
      case .forget:
        cancelled = nil
        publish(.idle)
      }
    }
  }

  // MARK: on the queue

  private func open(_ id: Int, phrase: String? = nil, after earlier: Take? = nil) {
    guard !isStopping else { return }
    wake.rest(true)
    // one the wake phrase started comes back where it was, unless v2t no longer listens there
    let isWoken = phrase != nil || (earlier?.phrase != nil && waking == .listening)
    let new = Take(id, app: desktop.frontApp(), from: isWoken ? wake : microphone, phrase: phrase, after: earlier)
    func start() throws -> String {
      try new.input.start(
        hear: { [live, keys] in
          if let level = new.hear($0) { live.level(level) }
          if new.hasFallenSilent(with: $0) { keys()?.fallSilent(id) }
        },
        switched: { [weak self] name in
          guard let self else { return }
          queue.async { self.moved(new, to: name) }
        })
    }
    do {
      let name: String
      do { name = try start() } catch {
        // a Bluetooth headset that changes how it works can refuse once, and the devices are read again at the next try
        log("Could not open the microphone (\(error)); trying once more")
        new.input.stop(keepOpenFor: 0)
        Thread.sleep(forTimeInterval: Self.reopenWait)
        name = try start()
      }
      new.note { $0.microphone = name }
      if isWoken { new.endOnSilence(of: equipment.settings.wakeSilenceSeconds, floor: wake.floor) }
      take = new
    } catch where earlier != nil {
      // Undo: what was said before the cancel is written as it is, rather than lost with the microphone
      log("Could not open the microphone (\(error)); writing what was said before the cancel")
      take = new
      show()
      stop()
    } catch {
      take = nil
      _ = isOver(id)
      let why = "Microphone unavailable: \(error.localizedDescription)."
      publish(.error, "\(why) If you just granted Microphone permission, restart v2t.")
      openMicrophoneSettings()
    }
  }

  /// Before the microphone is asked again: as long as Python's engine waits for the last close.
  static let reopenWait = 0.3

  private func show() {
    guard let take, !take.facts.isShown else { return }
    take.note { $0.isShown = true }
    (cancelled, warning, partial, notice) = (nil, "", "", "")
    if equipment.settings.pauseMusic { desktop.pauseMusic() }
    publish(.recording)
    if let name = take.input.standIn() { tell("Microphone missing, using \(name)") }
    let facts = take.facts
    if facts.isUnheard || facts.switchedTo != nil { moved(take, to: facts.isUnheard ? nil : facts.switchedTo) }
    inUse = equipment
    firstSinceUpdate = isLoading.speech && loads.afterUpdate(equipment.speechID)
    writing = Task(priority: .userInitiated) { [self, equipment] in await write(take, with: equipment) }
    if equipment.settings.recordingsKept > 0 || equipment.settings.saveHistory {
      take.save(to: Unfinished(in: folder))
      saveOn(take)
    }
    // a Bluetooth headset takes up to 2 s to give its first sound
    queue.asyncAfter(deadline: .now() + 3) { [self] in checkSound(of: take) }
  }

  /// Saves it as it grows, so that a crash costs little of it.
  private func saveOn(_ take: Take) {
    queue.asyncAfter(deadline: .now() + Unfinished.pause) { [self] in
      guard take === self.take, !take.isFinished else { return }
      take.save()
      saveOn(take)
    }
  }

  /// Says that the microphone gives nothing for as long as it does, not only once everything is said.
  private func checkSound(of take: Take) {
    guard take === self.take, !take.isFinished else { return }
    let name = take.facts.switchedTo ?? take.facts.microphone ?? "the microphone", text = "No sound from \(name)"
    if take.hasSound {
      guard notice == text else { return }
      notice = ""
      return publish(.recording)
    }
    if notice.isEmpty {
      log("\(text) since the recording began")
      notice = text
      publish(.recording)
    }
    queue.asyncAfter(deadline: .now() + 0.5) { [self] in checkSound(of: take) }
  }

  private func stop() {
    guard let take else { return }
    take.input.stop(keepOpenFor: 0)
    take.finish()
    take.save()  // the end of it, which its text is still to be made from
    publish(.transcribing)  // now: the piece in hand can take a slow Mac seconds
  }

  private func cancel() {
    guard let take else { return }  // it had no text and is over already
    take.input.stop(keepOpenFor: 0)
    writing?.cancel()
    take.finish(isCancelled: true)
    take.removeFile()
    (cancelled, self.take) = (take, nil)
    desktop.resumeMusic()
    publish(.cancelled)
  }

  /// `name` is nil while there is no microphone to go on with, which is said for as long as that is so.
  private func moved(_ take: Take, to name: String?) {
    guard !take.isFinished else { return }
    take.note { ($0.isUnheard, $0.switchedTo) = (name == nil, name ?? $0.switchedTo) }
    guard take === self.take, take.facts.isShown else { return }
    if let name { return tell("Switched to \(name)") }
    notice = "No microphone, trying again"
    publish(.recording)
  }

  /// Says `text` beside the recording for a moment.
  private func tell(_ text: String) {
    notice = text
    publish(.recording)
    queue.asyncAfter(deadline: .now() + 4) { [self] in
      guard notice == text else { return }
      notice = ""
      if state == .recording { publish(.recording) }
    }
  }

  private func publish(_ new: State, _ error: String = "") {
    guard !hasStopped else { return }
    (state, problem) = (isStopping ? .stopping : new, error)
    defer { checkDone() }
    let settings = equipment.settings
    let loading = loadingState
    var status: [String: JSONValue] = [
      "pid": .int(Int64(ProcessInfo.processInfo.processIdentifier)),
      "state": .text(loading ?? state.rawValue),
      "stt": .text(equipment.speechLabel), "cleanup": .text(equipment.cleaner == nil ? "off" : equipment.cleanerLabel),
      "mode": .text(settings.mode), "streaming": true, "live_transcript": .bool(settings.liveTranscript),
      "reload": .bool(reloadable), "restart_signal": "USR2",  // the signals this engine takes, for the app
      "stt_loading": .bool(isLoading.speech), "cleanup_loading": .bool(isLoading.cleaner),
      "config": .text(folder.config.path), "error": .text(error), "warning": .text(warning),
    ]
    if loading == "loading-stt", let take {
      status["stt_wait_since"] = .real(take.finishedAt)
      status["stt_after_update"] = .bool(firstSinceUpdate)
    }
    if waking != .off { status["wake"] = .text(waking.rawValue) }
    if state == .recording {
      status["hands_free"] = .bool(take?.facts.isHandsFree == true)
      if !notice.isEmpty { status["notice"] = .text(notice) }
      if !partial.isEmpty {
        let words = partial.split(whereSeparator: \.isWhitespace)
        status["words"] = .int(Int64(words.count))
        status["partial"] = .text(Self.end(of: words))
      }
    }
    do { try live.publish(status) } catch { log("Could not write the status: \(error)") }
  }

  /// The last 80 characters, from the start of a word.
  private static func end(of words: [Substring]) -> String {
    let text = words.joined(separator: " ")
    guard text.count > 80 else { return text }
    let end = text.suffix(80)
    return String(end[(end.firstIndex(of: " ").map(end.index(after:)) ?? end.startIndex)...])
  }

  // MARK: writing a dictation, in a task of its own

  func openMicrophoneSettings() {
    queue.async { [self] in
      if !hasOpenedSettings { desktop.openMicrophoneSettings() }
      hasOpenedSettings = true  // once is enough
    }
  }

  /// Says what goes on with `take`, unless another has begun or it was cancelled.
  func say(_ state: State, of take: Take, partial: String? = nil) {
    queue.async { [self] in
      guard take === self.take, partial == nil || self.state == .recording else { return }
      if let partial { self.partial = partial }
      publish(state)
    }
  }

  private func write(_ take: Take, with equipment: Equipment) async {
    #if os(macOS)
      let activity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Voice2Text dictation")
      defer { ProcessInfo.processInfo.endActivity(activity) }
    #endif
    var problem = "", warning: String?
    do {
      warning = try await Dictation(take: take, equipment: equipment, recorder: self).write()
    } catch is CancellationError {
      return  // `cancel` has seen to the rest
    } catch {
      problem = "\(error)"
      log("Dictation failed: \(error)")
    }
    queue.async { [self, problem, warning] in
      take.removeFile()
      if !take.facts.isPasted, !isOver(take.id) { return }  // Esc came first, and its command is on the way
      if self.take === take { self.take = nil }
      guard self.take?.facts.isShown != true else { return }  // the next one is under way
      desktop.resumeMusic()
      self.warning = warning ?? ""
      publish(problem.isEmpty ? .idle : .error, problem)
    }
  }
}

extension Recorder {
  /// Puts what a crash cut off into the history, one after the other. It is not pasted: the cursor is somewhere else by now.
  private func recover() {
    guard !cutOff.isEmpty, !isStopping else { return }
    recovering = Task(priority: .utility) { [self, cutOff, equipment] in
      for file in cutOff {
        do { try await recover(file, with: equipment) } catch { log("Could not recover a dictation cut off by a crash: \(error)") }
      }
    }
    cutOff = []
  }

  private func recover(_ file: URL, with equipment: Equipment) async throws {
    guard let file = try Unfinished.nextTry(file) else { return log("Deleting a recording cut off by a crash: no try gave a text") }
    guard let samples = try Unfinished.read(file), !AudioLevels(samples).isDead else {
      return try FileManager.default.removeItem(at: file)
    }
    let date = Unfinished.date(of: file) ?? Date(), settings = equipment.settings
    var isKept = false, isWritten: Bool? = false  // nil: nothing was said
    if settings.saveHistory {
      let take = Take(samples, from: date, input: microphone)
      do {
        _ = try await Dictation(take: take, equipment: equipment, recorder: self).write()
        (isKept, isWritten) = (take.facts.isKept, take.facts.isWritten)
      } catch {
        guard take.facts.isKept else { throw error }  // the next start tries again
        log("Could not write a dictation cut off by a crash: \(error)")
        isKept = true
      }
    } else {
      do { isKept = try keep(samples, from: date) != nil } catch { log("Could not keep the recording's audio: \(error)") }
    }
    if isWritten == false, !isKept, settings.saveHistory || settings.recordingsKept > 0 {
      return try Unfinished.putBack(file)  // a full disk may have room at the next start
    }
    try? FileManager.default.removeItem(at: file)
    let title = "v2t stopped while you were dictating"
    if isWritten == true {
      log("Recovered a dictation cut off by a crash")
      desktop.notify(title, "What you had said is in Recent Dictations.")
    } else if isKept, isWritten == false {
      desktop.notify(title, "Its recording is kept: v2t transcribe writes it.")
    }
  }
}

extension Task where Failure == any Error {
  /// Why it failed, once it is over.
  fileprivate var problem: (any Error)? {
    get async { if case .failure(let error) = await result { error } else { nil } }
  }
}
