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
  static let range = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

  private var link: CADisplayLink?
  private var until: TimeInterval = 0
  /// While the debug log is on: this opening's side of the trial.
  var trial: FrameTrial? { didSet { oldValue?.stop() } }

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
    trial?.typing = true
  }

  fileprivate func tick(_ l: CADisplayLink) {
    if l.timestamp >= until {
      l.isPaused = true
      trial?.typing = false
    }
  }

  /// Takes the display link out of the run loop (the keyboard closed).
  func stop() {
    link?.invalidate()
    link = nil
    trial = nil
  }

  /// The display link holds its target strongly: this holds the boost weakly.
  @MainActor private final class Target: NSObject {
    weak var boost: FrameRateBoost?
    init(_ b: FrameRateBoost) { boost = b }
    @objc func tick(_ l: CADisplayLink) { boost?.tick(l) }
  }
}

/// Tries a second way of asking for sooner frames, on every other opening of the keyboard and only while the debug log
/// is on, so that one person's ordinary typing compares both on the same phone and in the same apps. Hardly any of the
/// keyboard's frames came at 120 Hz with `FrameRateBoost` alone, for no reason the log could show. An opening that is
/// `sooner` also asks through a UIUpdateLink, which takes part in UIKit's own updates: for the fast rate while a finger
/// types, and for each frame to be shown as soon as it is drawn, one frame earlier than usual at either rate. Apple says
/// that costs power and drops frames when the work runs late, so both kinds of opening count the updates that did.
/// (Its low-latency touch delivery is for the Pencil only.)
@MainActor final class FrameTrial {
  let sooner: Bool
  private let link: UIUpdateLink
  private var updates = 0, missed = 0
  private var pending: (lift: TimeInterval?, report: (Drawn) -> Void)?

  /// The update that drew an edit. `spare` is the time left, in ms, when its changes went to the screen's own process:
  /// below zero they were late for their frame. `updates` and `missed` count all updates since the last report.
  struct Drawn {
    var sooner: Bool, fromLift: Double?, spare: Double, immediate: Bool, updates: Int, missed: Int
  }

  /// Which side the next opening is on: the other one from the last. Kept in the keyboard's own defaults, which it can
  /// write without Full Access.
  static func next(_ defaults: UserDefaults = .standard) -> Bool {
    let sooner = !defaults.bool(forKey: "frameTrialSooner")
    defaults.set(sooner, forKey: "frameTrialSooner")
    return sooner
  }

  init(view: UIView, sooner: Bool) {
    self.sooner = sooner
    link = UIUpdateLink(view: view)
    link.addAction(to: .afterCATransactionCommit) { [weak self] _, info in
      self?.committed(at: CACurrentMediaTime(), deadline: info.completionDeadlineTime, shown: info.estimatedPresentationTime,
                      immediate: info.isImmediatePresentationExpected)
    }
    link.wantsImmediatePresentation = sooner
    link.isEnabled = true
  }

  /// A finger is typing, until a short pause: only then does a `sooner` opening ask for updates of its own.
  var typing = false {
    didSet {
      guard sooner, typing != oldValue else { return }
      link.requiresContinuousUpdates = typing
      link.preferredFrameRateRange = typing ? FrameRateBoost.range : .default
    }
  }

  /// Reports the update that draws the edit just made; edits before it are drawn together and timed from the first.
  func arm(lift: TimeInterval?, report: @escaping (Drawn) -> Void) {
    if pending == nil { pending = (lift, report) }
  }

  func committed(at now: TimeInterval, deadline: TimeInterval, shown: TimeInterval, immediate: Bool) {
    updates += 1
    if now > deadline { missed += 1 }
    guard let p = pending else { return }
    pending = nil
    p.report(Drawn(sooner: sooner, fromLift: p.lift.map { (shown - $0) * 1000 }, spare: (deadline - now) * 1000, immediate: immediate,
                   updates: updates, missed: missed))
    updates = 0
    missed = 0
  }

  func stop() { link.isEnabled = false }
}
