import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Writes a debug log line for each finger that lands on the keyboard off the keys (`stray`: the suggestion bar,
/// the recording panel or the space around them), and for each finger that lands on the keys but never reaches
/// them (`lost`: a gesture recogniser took it first). A letter missing from a word with a gap of about two keys'
/// time where it belongs reads as a tap that never reached the keys; these say whether such taps reach the keyboard
/// at all, where they land, and which recognisers held them. Every finger also gets a `touch` line once it lifts,
/// with how large its contact was: read from the keyboard's window, the first place in this process a touch comes to,
/// so a tap with no `touch` line is one iOS never passed on. It watches only: it never recognises, delays or
/// cancels a touch, so the views under it get every touch as before.
final class StrayTouchLog: UIGestureRecognizer, UIGestureRecognizerDelegate {
  /// The keys' view: touches in it are logged as `down` already.
  weak var keys: KeyboardView?
  /// Called with each stray touch's point in the keys' view and the name of the view it landed in.
  var onStray: ((CGPoint, String) -> Void)?
  /// The point, cancellation, recognisers and Clear generation at touch end, before any wait.
  var onLost: ((CGPoint, Bool, [String], Int) -> Void)?
  /// Called with each touch once it ends and is known to have reached the keys or not, and the Clear generation then.
  var onTouch: ((Contact, Int) -> Void)?

  /// A finger from landing to lift: `radius` is the largest its contact measured, in points, and `reached` whether the
  /// keys got its start (nil when it landed off them).
  struct Contact {
    var began: TimeInterval, ended: TimeInterval, radius: CGFloat, cancelled: Bool, reached: Bool? = nil
  }
  private var contacts: [ObjectIdentifier: (began: TimeInterval, radius: CGFloat)] = [:]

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

  /// Leave the observer out of touch delivery entirely when the log is off or the field is excluded.
  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    keys?.debugLog?.isOn == true
  }

  /// A recogniser that takes a touch would otherwise end this one, and the touch it took would go unreported.
  override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

  override func reset() { contacts = [:] }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    for touch in touches {
      contacts[ObjectIdentifier(touch)] = (touch.timestamp, touch.majorRadius)
      guard let keys, let hit = touch.view, !hit.isDescendant(of: keys) else { continue }
      onStray?(touch.location(in: keys), String(describing: type(of: hit)))
    }
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    for touch in touches {
      let id = ObjectIdentifier(touch)
      if let c = contacts[id], touch.majorRadius > c.radius { contacts[id]?.radius = touch.majorRadius }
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
    guard let keys, let log = keys.debugLog, log.isOn else { return }
    let generation = log.generation.current  // before any wait: a Clear meanwhile drops these lines
    for touch in touches {
      let landed = contacts.removeValue(forKey: ObjectIdentifier(touch)) ?? (touch.timestamp, touch.majorRadius)
      var contact = Contact(began: landed.began, ended: touch.timestamp, radius: max(landed.radius, touch.majorRadius), cancelled: cancelled)
      if touch.view?.isDescendant(of: keys) == true { contact.reached = keys.took(touch) }
      // Most starts arrived already. Only a missing start needs recogniser details and a delayed recheck.
      guard contact.reached == false else { onTouch?(contact, generation); continue }
      let p = touch.location(in: keys)
      let holders = (touch.gestureRecognizers ?? []).filter { $0 !== self }
        .map { "\(type(of: $0)):\($0.state.rawValue)\($0.delaysTouchesBegan ? ":delays" : "")" }
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { [weak self, weak keys, weak log, contact] in
        guard let self, let keys, let log, keys.debugLog === log, log.isOn else { return }
        let reached = keys.took(touch)
        var settled = contact
        settled.reached = reached
        onTouch?(settled, generation)
        if !reached { onLost?(p, cancelled, holders, generation) }
      }
    }
  }

  func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
