import Foundation
import V2TCore
import V2TStore

/// Listens for the wake phrase through the Mac's own microphone, all on this Mac and with the speech model in use: it writes
/// down the first 2.5 s of whatever is said, and lets go of all that does not open with the phrase (`Listener` and
/// `_check_wake` in v2t/wake.py and v2t/app.py).
///
/// It is the microphone of the dictation the phrase starts, too. That one begins with the phrase itself, so whatever was said
/// before it was recognised is in it.
final class WakeListener: AudioInput, @unchecked Sendable {  // what changes is touched on `queue` only
  enum State: String { case off = "", listening, unavailable }
  struct Closed: LocalizedError { let errorDescription: String? = "v2t does not listen for the wake phrase" }

  /// Older than this, in samples, a phrase starts nothing: that would come as a surprise.
  private static let stale = 5 * 16_000

  private let queue = DispatchQueue(label: "v2t.wake", qos: .userInitiated)
  private let microphone: any AudioInput, isInCall: @Sendable () -> Bool
  private let begin: @Sendable () -> Bool, changed: @Sendable (State) -> Void

  private var phrase: String?, model: Task<any SpeechModel, any Error>?
  private var state = State.off, name = "", lastSign = 0.0
  private var finder = SpeechFinder(), isResting = false
  /// The last seconds, up to what `finder` has heard.
  private var recent: [Float] = []
  /// Speech being written down, the last that came meanwhile, and what opened with the phrase, which may be another by now.
  private var checking: SpeechFinder.Speech?, waiting: SpeechFinder.Speech?, begun: (speech: SpeechFinder.Speech, phrase: String)?
  /// Who records the dictation the phrase started.
  private var hear: (@Sendable ([Float]) -> Void)?, switched: (@Sendable (String?) -> Void)?

  /// `begin` starts a dictation that records from here, unless another goes on. `changed` hears how the listening goes.
  init(
    _ microphone: any AudioInput, isInCall: @escaping @Sendable () -> Bool, begin: @escaping @Sendable () -> Bool,
    changed: @escaping @Sendable (State) -> Void
  ) {
    (self.microphone, self.isInCall, self.begin, self.changed) = (microphone, isInCall, begin, changed)
  }

  /// Nil: for nothing any more, once a dictation from here is over.
  func listen(for phrase: String?, with model: Task<any SpeechModel, any Error>?) {
    queue.async { [self] in
      if phrase != self.phrase { forget() }
      (self.phrase, self.model) = (phrase, model)
      settle()
    }
  }

  /// While a dictation is recorded or written, what is said is not the phrase; nor is what was said before it any more.
  func rest(_ isResting: Bool) {
    queue.async { [self] in
      self.isResting = isResting
      forget()
    }
  }

  /// Opens the microphone again where it has gone quiet without a word: the Mac slept, or its lid was closed. Call it now and
  /// then. To a dictation from here that was a silence, which ends it: the microphone may be gone for good, with its display.
  func keepOn(at now: Double = now) {
    queue.async { [self] in
      guard phrase != nil || hear != nil, begun == nil, now - lastSign > 10 else { return }
      hear?([Float](repeating: 0, count: 10 * 16_000))
      if state == .listening { microphone.stop(keepOpenFor: 0) }
      open()
    }
  }

  // MARK: AudioInput, for the dictation

  func start(hear: @escaping @Sendable ([Float]) -> Void, switched: @escaping @Sendable (String?) -> Void) throws -> String {
    try queue.sync {
      guard state == .listening else { throw Closed() }
      if let begun {
        hear(Array(recent.suffix(finder.heard - begun.speech.range.lowerBound)))
        finder.settle(at: begun.speech.floor)  // what was said since has filled the last seconds
      }
      (self.hear, self.switched, begun) = (hear, switched, nil)
      return name
    }
  }

  func stop(keepOpenFor seconds: Double) {
    queue.sync {
      (hear, switched) = (nil, nil)
      settle()
    }
  }

  /// The phrase that starts a dictation now.
  var heard: String? { queue.sync { begun?.phrase } }

  /// The room's own noise, in dB of full scale.
  var floor: Double { queue.sync { finder.floor } }

  // MARK: on the queue

  /// What was said so far is not the phrase.
  private func forget() {
    (checking, waiting) = (nil, nil)
    finder.restart()
  }

  private func settle() {
    guard hear == nil, begun == nil else { return }
    if phrase == nil, state != .off {
      if state == .listening { microphone.stop(keepOpenFor: 0) }
      (checking, waiting, recent, finder) = (nil, nil, [], SpeechFinder())
      become(.off)
    } else if phrase != nil, state != .listening {
      open()
    }
  }

  private func open() {
    lastSign = Self.now
    do {
      let old = name
      name = try microphone.start(
        hear: { [weak self] samples in
          guard let self else { return }
          queue.async { self.take(samples) }
        }, switched: { _ in })
      if name != old { switched?(name) }
      if state != .listening { log("Listening for the wake phrase through \(name)") }
      become(.listening)
    } catch {
      if state != .unavailable { log("Not listening for the wake phrase: \(error.localizedDescription)") }
      become(.unavailable)
    }
  }

  private func become(_ new: State) {
    guard new != state else { return }
    state = new
    changed(new)
  }

  private func take(_ samples: [Float]) {
    guard state == .listening else { return }
    lastSign = Self.now
    recent += samples
    if recent.count > 30 * 16_000 { recent.removeFirst(recent.count - 15 * 16_000) }
    hear?(samples)
    guard let speech = finder.hear(samples, isResting: isResting, isInCall: isInCall).last, begun == nil else { return }
    waiting = speech
    check()
  }

  /// Writes down the speech that waits, one at a time.
  private func check() {
    guard checking == nil, let speech = waiting, let model else { return }
    (checking, waiting) = (speech, nil)
    let samples = Array(recent.suffix(finder.heard - speech.range.lowerBound).prefix(speech.range.count))
    Task { [self] in
      var text = ""
      do {
        // a model that is slow, or still loading, is not given what is no longer the phrase: the dictation it has now comes first
        if let model = try? await model.value, isStillWanted(speech) { text = try await model.transcribe(samples) }
      } catch { log("The speech model did not take what may be the wake phrase: \(error)") }
      queue.async { [self, text] in checked(speech, text) }
    }
  }

  private func isStillWanted(_ speech: SpeechFinder.Speech) -> Bool { queue.sync { checking == speech && isFresh(speech) } }
  private func isFresh(_ speech: SpeechFinder.Speech) -> Bool { finder.heard - speech.range.upperBound <= Self.stale }

  private func checked(_ speech: SpeechFinder.Speech, _ text: String) {
    guard checking == speech else { return }  // a dictation came between
    checking = nil
    if let phrase, WakePhrase.opens(text, with: phrase), isFresh(speech), !isInCall(), begin() {
      log("Heard the wake phrase")
      (begun, waiting) = ((speech, phrase), nil)
    } else {
      check()
    }
  }

  static var now: Double { ProcessInfo.processInfo.systemUptime }
}
