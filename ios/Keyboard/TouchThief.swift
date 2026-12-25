#if targetEnvironment(simulator)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// UI tests only: takes the first tap on one key before the keys see it, as a system gesture can, so a test can show
/// that the debug log's watcher (`StrayTouchLog`) reports a tap the keys never got.
final class TouchThief: UIGestureRecognizer, UIGestureRecognizerDelegate {
  private let key: String
  private var done = false

  init(key: String) {
    self.key = key
    super.init(target: nil, action: nil)
    delaysTouchesBegan = true
    delegate = self
  }

  func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    guard !done, let keys = view as? KeyboardView else { return false }
    return keys.layout.key(at: touch.location(in: keys))?.id == key
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
    done = true
    state = .ended
  }
}
#endif
