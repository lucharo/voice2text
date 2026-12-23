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
  let desktop: any Desktop, isOver: @Sendable (Int) -> Bool
  let folder: StoreFolder, history: History, recordings: Recordings

  private var equipment: Equipment, isLoading = (speech: false, cleaner: false)
  private var take: Take? { didSet { if take == nil { inUse = nil } } }
  private var writing: Task<Void, Never>?
  /// What `take` is written with, whatever the settings say since.
  private var inUse: Equipment?
  private var cancelled: Take?
  private var isStopping = false, hasStopped = false, whenDone: [@Sendable () -> Void] = []
  /// Until then the second tap of two may come.
  private var tapEnds = DispatchTime.now()
  private var state = State.idle, warning = "", partial = "", notice = "", hasOpenedSettings = false

  /// `isOver`: `KeyListener.end`.
  public init(
    _ equipment: Equipment, in folder: StoreFolder, version: String, microphone: any AudioInput, desktop: any Desktop,
    isOver: @escaping @Sendable (Int) -> Bool
  ) {
    (self.equipment, self.folder, self.microphone, self.desktop, self.isOver) = (equipment, folder, microphone, desktop, isOver)
    history = History(in: folder, version: version)
    recordings = Recordings(in: folder)
    live = LiveStatus(in: folder)
    use(equipment)
  }

  /// Other settings or models, from the next dictation on. One released before they have loaded waits for them.
  public func use(_ equipment: Equipment) { change { _, _ in equipment } }

  /// The same, made from what is used now and the task that still writes with it: when that ends, its models are free.
  func change(_ make: @escaping @Sendable (Equipment, Task<Void, Never>?) -> Equipment) {
    queue.async { [self] in
      let old = equipment
      equipment = make(old, writing)
      // one replaced before any dictation used it need not load any more
      if old.speech != equipment.speech, old.speech != inUse?.speech { old.speech.cancel() }
      if old.cleaner != equipment.cleaner, old.cleaner != inUse?.cleaner { old.cleaner?.cancel() }
      // each waits with its own model only: a replaced one must be free before the next is loaded
      let speech = equipment.speech, cleaner = equipment.cleaner
      isLoading = (true, cleaner != nil)
      Task {
        let problem = await speech.problem
        queue.async { [self] in
          guard equipment.speech == speech else { return }
          (isLoading.speech, equipment.speechFailed) = (false, problem != nil)
          loaded(problem.map { "The speech model did not load: \($0)" })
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
    if state == .idle, let problem { return publish(.error, problem) }
    if state == .idle || state == .transcribing { publish(state) }  // which no longer says it loads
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

  /// The end: what is being recorded is dropped, what was released is still pasted.
  func finish() async {
    let last = await withCheckedContinuation { done in
      queue.async { [self] in
        isStopping = true
        if let take, !take.isFinished {
          microphone.stop(keepOpenFor: 0)
          writing?.cancel()
          take.finish(isCancelled: true)
          (self.take, writing) = (nil, nil)
        }
        publish(state)
        done.resume(returning: writing?.isCancelled == true ? nil : writing)  // that may wait for a model to load
      }
    }
    await last?.value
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

  private func open(_ id: Int, after earlier: Take? = nil) {
    guard !isStopping else { return }
    let new = Take(id, app: desktop.frontApp(), after: earlier)
    do {
      let name = try microphone.start(
        hear: { [live] in if let level = new.hear($0) { live.level(level) } },
        switched: { [weak self] name in
          guard let self else { return }
          queue.async { self.moved(new, to: name) }
        })
      new.note { $0.microphone = name }
      take = new
    } catch {
      take = nil
      _ = isOver(id)
      let why = "Microphone unavailable: \(error.localizedDescription)."
      publish(.error, "\(why) If you just granted Microphone permission, restart v2t.")
      openMicrophoneSettings()
    }
  }

  private func show() {
    guard let take, !take.facts.isShown else { return }
    take.note { $0.isShown = true }
    (cancelled, warning, partial, notice) = (nil, "", "", "")
    if equipment.settings.pauseMusic { desktop.pauseMusic() }
    publish(.recording)
    inUse = equipment
    writing = Task(priority: .userInitiated) { [self, equipment] in await write(take, with: equipment) }
  }

  private func stop() {
    guard let take else { return }
    microphone.stop(keepOpenFor: 0)
    take.finish()
    if isLoading.speech || isLoading.cleaner { publish(.transcribing) }  // which says what it waits for
  }

  private func cancel() {
    guard let take else { return }  // it had no text and is over already
    microphone.stop(keepOpenFor: 0)
    writing?.cancel()
    take.finish(isCancelled: true)
    (cancelled, self.take) = (take, nil)
    desktop.resumeMusic()
    publish(.cancelled)
  }

  private func moved(_ take: Take, to name: String) {
    take.note { $0.switchedTo = name }
    guard take === self.take, take.facts.isShown else { return }
    let text = "Switched to \(name)"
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
    state = isStopping ? .stopping : new
    defer { checkDone() }
    let settings = equipment.settings, isWaiting = state == .transcribing && (isLoading.speech || isLoading.cleaner)
    var status: [String: JSONValue] = [
      "pid": .int(Int64(ProcessInfo.processInfo.processIdentifier)),
      "state": .text(isWaiting ? isLoading.speech ? "loading-stt" : "loading-cleanup" : state.rawValue),
      "stt": .text(equipment.speechLabel), "cleanup": .text(equipment.cleaner == nil ? "off" : equipment.cleanerLabel),
      "mode": .text(settings.mode), "streaming": true, "live_transcript": .bool(settings.liveTranscript),
      "reload": true, "restart_signal": "USR2",  // the signals this engine takes, for the app
      "stt_loading": .bool(isLoading.speech), "cleanup_loading": .bool(isLoading.cleaner),
      "config": .text(folder.config.path), "error": .text(error), "warning": .text(warning),
    ]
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
      if !take.facts.isPasted, !isOver(take.id) { return }  // Esc came first, and its command is on the way
      if self.take === take { self.take = nil }
      guard self.take?.facts.isShown != true else { return }  // the next one is under way
      desktop.resumeMusic()
      self.warning = warning ?? ""
      publish(problem.isEmpty ? .idle : .error, problem)
    }
  }
}

extension Task where Failure == any Error {
  /// Why it failed, once it is over.
  fileprivate var problem: (any Error)? {
    get async { if case .failure(let error) = await result { error } else { nil } }
  }
}
