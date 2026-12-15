import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Writes a debug log line for each finger that lands on the keyboard off the keys (`stray`: the suggestion bar,
/// the recording panel or the space around them), and for each finger that lands on the keys but never reaches
/// them (`lost`: a gesture recogniser took it first). A letter missing from a word with a gap of about two keys'
/// time where it belongs reads as a tap that never reached the keys; these say whether such taps reach the keyboard
/// at all, where they land, and which recognisers held them. It watches only: it never recognises, delays or
/// cancels a touch, so the views under it get every touch as before.
final class StrayTouchLog: UIGestureRecognizer, UIGestureRecognizerDelegate {
  /// The keys' view: touches in it are logged as `down` already.
  weak var keys: UIView?
  /// Called with each stray touch's point in the keys' view and the name of the view it landed in.
  var onStray: ((CGPoint, String) -> Void)?
  /// Whether the keys' view got this touch's start (and forgets it): asked once the touch has ended.
  var keysTook: ((UITouch) -> Bool)?
  /// Read when a touch on the keys ends, before the wait: whether the log may record it then (it is on, and the
  /// field is not one it skips), and the log's Clear generation, so a field change or a Clear during the wait
  /// still applies to it.
  var logContext: (() -> (on: Bool, generation: Int?))?
  /// Called with a lost touch's point in the keys' view, whether iOS cancelled it, the recognisers it went to and
  /// the generation `logContext` gave.
  var onLost: ((CGPoint, Bool, [String], Int?) -> Void)?

  /// How long after a touch ends to ask whether the keys got it: a recogniser that delays touches hands the start
  /// and the end over together once it fails, after the end reaches this recogniser.
  static let settle: TimeInterval = 0.5

  override init(target: Any?, action: Selector?) {
    super.init(target: target, action: action)
    cancelsTouchesInView = false
    delaysTouchesBegan = false
    delaysTouchesEnded = false
    delegate = self
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    guard let onStray else { return }
    for touch in touches {
      guard let keys, let hit = touch.view, !hit.isDescendant(of: keys) else { continue }
      onStray(touch.location(in: keys), String(describing: type(of: hit)))
    }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
    check(touches, cancelled: false)
    if numberOfTouches == touches.count { state = .failed }
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
    check(touches, cancelled: true)
    if numberOfTouches == touches.count { state = .failed }
  }

  private func check(_ touches: Set<UITouch>, cancelled: Bool) {
    guard let keys else { return }
    let context = logContext?() ?? (on: false, generation: nil)
    for touch in touches {
      guard let hit = touch.view, hit.isDescendant(of: keys) else { continue }
      let p = touch.location(in: keys)
      let holders = context.on ? (touch.gestureRecognizers ?? []).filter { $0 !== self }
        .map { "\(type(of: $0)):\($0.state.rawValue)\($0.delaysTouchesBegan ? ":delays" : "")" } : []
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { [weak self] in
        // asked even when nothing is recorded, so the keys forget the touch
        guard let self, self.keysTook?(touch) == false, context.on else { return }
        self.onLost?(p, cancelled, holders, context.generation)
      }
    }
  }

  func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
