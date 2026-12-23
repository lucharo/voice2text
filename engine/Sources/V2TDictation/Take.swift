import Foundation

/// One recording, from the key press on. `hear` comes from the microphone's thread, everything else from the recorder or
/// from the task that writes it.
final class Take: @unchecked Sendable {  // `lock` is held around all that changes
  struct Facts {
    var microphone: String?, switchedTo: String?, isShown = false, isHandsFree = false, isPasted = false
  }

  let id: Int, app: FrontApp?
  /// Something new to look at: a tenth of a second of audio, or the end.
  let news: AsyncStream<Void>

  private let lock = NSLock(), tell: AsyncStream<Void>.Continuation
  private var samples: [Float], told = 0, now = Facts()
  private var loudest: Float = 0, sinceLevel = 0, finished = 0.0, cancelled = false

  /// `earlier`: a cancelled one that goes on.
  init(_ id: Int, app: FrontApp?, after earlier: Take? = nil) {
    (self.id, self.app, samples) = (id, app, earlier?.audio() ?? [])
    (news, tell) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
  }

  var facts: Facts { lock.withLock { now } }
  /// Changes them in one go: a microphone may take over just as the text is pasted.
  func note(_ change: (inout Facts) -> Void) { lock.withLock { change(&now) } }

  func audio(from start: Int = 0) -> [Float] { lock.withLock { Array(samples[min(start, samples.count)...]) } }

  /// Takes the next few milliseconds. Returns how loud the last 20 ms were at their loudest, once they are over and the
  /// recording is shown.
  func hear(_ block: [Float]) -> Float? {
    lock.withLock {
      samples += block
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

  /// No more audio comes. `isCancelled`: nor is it written.
  func finish(isCancelled: Bool = false) {
    lock.withLock { (finished, cancelled) = (ProcessInfo.processInfo.systemUptime, isCancelled) }
    tell.finish()
  }

  var isFinished: Bool { lock.withLock { finished > 0 } }
  var isCancelled: Bool { lock.withLock { cancelled } }

  /// Seconds since then: what the user has waited.
  var sinceFinish: Double { ProcessInfo.processInfo.systemUptime - lock.withLock { finished } }
}
