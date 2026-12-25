import QuartzCore
import UIKit

/// Asks Core Animation for the screen's top rate while a finger types, so a key's change reaches the screen in two
/// 120 Hz frames instead of two 60 Hz ones (#237). A keyboard extension, like an app, draws at 60 Hz at most on a
/// ProMotion iPhone unless its Info.plist sets `CADisableMinimumFrameDurationOnPhone`, and even then Core Animation
/// picks a rate only from what is animating: a key's letter, the bar's words and a balloon change without an
/// animation, so the keyboard's frames stayed at 60 Hz and each edit showed 33 ms after it was handled. A display
/// link asking for 120 Hz, running from a finger's touch until a short pause in typing, holds the faster rate for
/// those frames; it does no work of its own, and is paused (costing nothing) the rest of the time.
@MainActor final class FrameRateBoost {
  /// How long after the last touch the fast rate is kept: past a pause between two keys of quick typing
  /// (about 100 to 300 ms), so it does not drop and rise again between them.
  static let hold: TimeInterval = 0.5

  private var link: CADisplayLink?
  private var until: TimeInterval = 0

  /// A finger touched or moved: keep the fast rate until `hold` after now.
  func touch() {
    until = CACurrentMediaTime() + Self.hold
    if link == nil {
      let l = CADisplayLink(target: Target(self), selector: #selector(Target.tick(_:)))
      l.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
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
