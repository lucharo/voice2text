import QuartzCore
import UIKit

/// Asks Core Animation for the screen's top rate while a finger types (#237). A ProMotion iPhone needs
/// `CADisableMinimumFrameDurationOnPhone` to draw above 60 Hz, and a key's letter, the bar's words and a balloon
/// change without an animation to keep the rate up. The display link pauses between bursts of typing.
@MainActor final class FrameRateBoost {
  /// How long after the last touch the fast rate is kept: past a pause between two keys of quick typing
  /// (about 100 to 300 ms), so it does not drop and rise again between them.
  static let hold: TimeInterval = 0.5
  static let range = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

  private var link: CADisplayLink?
  private var until: TimeInterval = 0

  /// A finger touched or moved: keep the fast rate until `hold` after now.
  func touch() {
    until = CACurrentMediaTime() + Self.hold
    if link == nil {
      let l = CADisplayLink(target: Target(self), selector: #selector(Target.tick(_:)))
      l.preferredFrameRateRange = Self.range
      l.add(to: .main, forMode: .common)
      link = l
    }
    link?.isPaused = false
  }

  fileprivate func tick(_ l: CADisplayLink) {
    if l.timestamp >= until { l.isPaused = true }
  }

  /// Takes the display link out of the run loop (the keyboard closed).
  func stop() {
    link?.invalidate()
    link = nil
  }

  /// The display link holds its target strongly: this holds the boost weakly.
  @MainActor private final class Target: NSObject {
    weak var boost: FrameRateBoost?
    init(_ b: FrameRateBoost) { boost = b }
    @objc func tick(_ l: CADisplayLink) { boost?.tick(l) }
  }
}

/// Observes UIKit's updates for the debug log without asking for any of its own.
@MainActor final class DrawnTimer {
  private let link: UIUpdateLink
  private var updates = 0, missed = 0
  private var pending: (lift: TimeInterval?, edited: TimeInterval, report: (Drawn) -> Void)?

  /// The update that drew an edit. `spare` is the time left, in ms, when its changes went to the screen's own process:
  /// below zero they were late for their frame. `updates` and `missed` count all updates since the last report.
  struct Drawn: Equatable {
    var fromLift: Double?
    var fromEdit: Double, spare: Double, updates: Int, missed: Int
  }

  init(view: UIView) {
    link = UIUpdateLink(view: view)
    link.addAction(to: .afterCATransactionCommit) { [weak self] _, info in
      self?.committed(at: CACurrentMediaTime(), deadline: info.completionDeadlineTime, shown: info.estimatedPresentationTime)
    }
    link.isEnabled = true
  }

  /// Reports the update that draws the edit just made; edits before it are drawn together and timed from the first.
  func arm(lift: TimeInterval?, edited: TimeInterval, report: @escaping (Drawn) -> Void) {
    if pending == nil { pending = (lift, edited, report) }
  }

  func committed(at now: TimeInterval, deadline: TimeInterval, shown: TimeInterval) {
    updates += 1
    if now > deadline { missed += 1 }
    guard let p = pending else { return }
    pending = nil
    p.report(Drawn(fromLift: p.lift.map { (shown - $0) * 1000 }, fromEdit: (shown - p.edited) * 1000,
                   spare: (deadline - now) * 1000, updates: updates, missed: missed))
    updates = 0
    missed = 0
  }

  func stop() { link.isEnabled = false }
}
