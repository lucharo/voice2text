import Foundation
import V2TStore

/// One recording, from the key press on. `hear` comes from the microphone's thread, everything else from the recorder or
/// from the task that writes it.
final class Take: @unchecked Sendable {  // `lock` is held around all that changes
  struct Facts {
    var microphone: String?, switchedTo: String?, isUnheard = false, isShown = false, isHandsFree = false, isPasted = false
    /// Of one a crash cut off. `isWritten`: whether the history has its text, nil where nothing was said.
    var isKept = false, isWritten: Bool?
    /// The model has loaded and finished waking from idle for this dictation.
    var speechReadyAt: Double?
    var waitingForCleanup = false
  }

  let id: Int, app: FrontApp?, input: any AudioInput
  /// The wake phrase, where that started it: it is not part of the text.
  let phrase: String?
  /// Something new to look at: a tenth of a second of audio, or the end.
  let news: AsyncStream<Void>
  /// When it was made, where a crash cut it off: it is over, and its text is not pasted.
  let cutOff: Date?

  private let lock = NSLock(), tell: AsyncStream<Void>.Continuation
  private var samples: [Float], told = 0, now = Facts()
  private var loudest: Float = 0, sinceLevel = 0, finished = 0.0, cancelled = false, heard: Bool
  /// Samples until silence ends it, how many of them have passed, and what is louder than silence.
  private var silence: (limit: Int, passed: Int, level: Double)?
  private var file: Unfinished?

  /// `earlier`: a cancelled one that goes on.
  init(_ id: Int, app: FrontApp?, from input: any AudioInput, phrase: String? = nil, after earlier: Take? = nil) {
    (self.id, self.app, self.input, self.phrase, samples) = (id, app, input, phrase ?? earlier?.phrase, earlier?.audio() ?? [])
    (heard, cutOff) = (earlier?.hasSound ?? false, nil)
    (news, tell) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
  }

  /// What a crash left of one.
  init(_ samples: [Float], from date: Date, input: any AudioInput) {
    (id, app, self.input, phrase, self.samples) = (0, nil, input, nil, samples)
    (heard, cutOff) = (true, date)
    (news, tell) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    finish()
  }

  /// Saves what is new of it to its file, or to `new` from now on.
  func save(to new: Unfinished? = nil) {
    let file = lock.withLock {
      self.file = new ?? self.file
      return self.file
    }
    file?.save({ [weak self] in self?.audio(from: $0) ?? [] }) { log("Could not save the recording while it goes on: \($0)") }
  }
  /// Its text is made, or it was dropped.
  func removeFile() { lock.withLock { file }?.remove() }

  var facts: Facts { lock.withLock { now } }
  /// Changes them in one go: a microphone may take over just as the text is pasted.
  func note(_ change: (inout Facts) -> Void) { lock.withLock { change(&now) } }

  func audio(from start: Int = 0) -> [Float] { lock.withLock { Array(samples[min(start, samples.count)...]) } }

  /// Takes the next few milliseconds. Returns how loud the last 20 ms were at their loudest, once they are over and the
  /// recording is shown.
  func hear(_ block: [Float]) -> Float? {
    lock.withLock {
      samples += block
      heard = heard || block.contains { abs($0) >= 1e-4 }
      if samples.count - told >= 1600 {
        told = samples.count
        tell.yield()
      }
      guard now.isShown, !block.isEmpty else { return nil }
      loudest = max(loudest, (block.reduce(0) { $0 + $1 * $1 } / Float(block.count)).squareRoot())
      sinceLevel += block.count
      guard sinceLevel >= 320 else { return nil }
      defer { (loudest, sinceLevel) = (0, 0) }
      return loudest
    }
  }

  /// From here on, `seconds` without a word are to end it. `floor` is how loud the room is by itself, in dB of full scale.
  func endOnSilence(of seconds: Int, floor: Double) {
    lock.withLock { silence = (seconds * 16_000, 0, max(floor + SpeechFinder.margin, SpeechFinder.quietest)) }
  }

  /// Whether the silence has now lasted that long, once.
  func hasFallenSilent(with block: [Float]) -> Bool {
    lock.withLock {
      guard let (limit, passed, level) = silence, !block.isEmpty else { return false }
      let quiet = SpeechFinder.level(block) > level ? 0 : passed + block.count
      silence = quiet >= limit ? nil : (limit, quiet, level)
      return quiet >= limit
    }
  }

  /// No more audio comes. `isCancelled`: nor is it written.
  func finish(isCancelled: Bool = false) {
    lock.withLock { (finished, cancelled) = (ProcessInfo.processInfo.systemUptime, isCancelled) }
    tell.finish()
  }

  /// Whether the microphone gave any sound: a working one hears at least its room.
  var hasSound: Bool { lock.withLock { heard } }

  var isFinished: Bool { lock.withLock { finished > 0 } }
  var isCancelled: Bool { lock.withLock { cancelled } }

  var finishedAt: Double { lock.withLock { finished } }

  /// Time spent transcribing after release, excluding any wait for the model.
  var transcriptionSeconds: Double {
    ProcessInfo.processInfo.systemUptime - lock.withLock { max(finished, now.speechReadyAt ?? 0) }
  }
}
