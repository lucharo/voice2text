import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Writes a debug log line for each finger that lands on the keyboard off the keys: the suggestion bar, the
/// recording panel or the space around them. A letter missing from a word with a gap of about two keys' time where
/// it belongs reads as a tap that never reached the keys; this says whether such taps reach the keyboard at all
/// and where they land. It watches only: it never recognises, delays or cancels a touch, so the views under it get
/// every touch as before.
final class StrayTouchLog: UIGestureRecognizer, UIGestureRecognizerDelegate {
  /// The keys' view: touches in it are logged as `down` already.
  weak var keys: UIView?
  /// Called with each stray touch's point in the keys' view and the name of the view it landed in.
  var onStray: ((CGPoint, String) -> Void)?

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

  // never begins: once every finger is up UIKit fails it and it starts again with the next touch
  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
    if numberOfTouches == touches.count { state = .failed }
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
    if numberOfTouches == touches.count { state = .failed }
  }

  func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
