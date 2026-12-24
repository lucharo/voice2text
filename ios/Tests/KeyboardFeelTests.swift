import Testing
import UIKit
@testable import V2TKeyboardCore

/// The key area in a real window, where Core Animation runs its implicit animations: what a key press leaves
/// moving on screen after it. Apple's keys change at once.
@MainActor struct KeyboardFeelTests {
  /// Every layer under `l`, itself included, that has an animation running.
  func animated(_ l: CALayer) -> [String] {
    (l.animationKeys() ?? []).map { "\(type(of: l)).\($0)" } + (l.sublayers ?? []).flatMap(animated)
  }

  /// Runs `body` with `view` on screen and drawn once, so a later change is a change to what is shown.
  func onScreen(_ view: UIView, _ body: () async throws -> Void) async throws {
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
    window.addSubview(view)
    window.isHidden = false
    defer { window.isHidden = true }
    window.layoutIfNeeded()
    CATransaction.flush()
    try await Task.sleep(for: .milliseconds(500))  // whatever appearing animates is over
    #expect(animated(view.layer) == [])
    try await body()
  }

  func shown(_ body: (KeyboardView) async throws -> Void) async throws {
    let layout = KeyboardLayout(width: 402)
    let view = KeyboardView(layout: layout)
    view.frame = CGRect(x: 0, y: SuggestionBar.height, width: layout.width, height: layout.height)
    let input = UIView(frame: CGRect(x: 0, y: 300, width: layout.width, height: view.frame.maxY))  // the extension's own view
    input.addSubview(view)
    view.setShift(.on, manual: false)
    try await onScreen(input) { try await body(view) }
  }

  @Test func suggestionsChangeAtOnce() async throws {
    let bar = SuggestionBar(frame: CGRect(x: 0, y: 300, width: 402, height: SuggestionBar.height))
    let words = { (a: String, b: String) in [Suggestion(word: a, kind: .typed, score: 0), Suggestion(word: b, kind: .completion, score: 1)] }
    bar.show(words("hel", "hello"), pending: nil)
    try await onScreen(bar) {
      bar.show(words("help", "helped"), pending: "helped")
      bar.window?.layoutIfNeeded()
      CATransaction.flush()
      #expect(animated(bar.layer) == [])
    }
  }

  @Test func shiftChangesTheLettersAtOnce() async throws {
    try await shown { view in
      view.setShift(.off, manual: false)
      CATransaction.flush()
      #expect(animated(view.layer) == [])
    }
  }

  /// Something else on screen changed first in the same turn, as when a letter is typed.
  @Test func lettersChangeAtOnceAfterAnotherChange() async throws {
    try await shown { view in
      let other = CALayer()
      view.superview?.layer.addSublayer(other)
      view.setShift(.off, manual: false)
      CATransaction.flush()
      #expect(animated(view.layer) == [])
    }
  }

  // MARK: the balloon

  /// A finger at a key's centre.
  final class Finger: UITouch {
    var point = CGPoint.zero
    override func location(in view: UIView?) -> CGPoint { point }
    let landed = ProcessInfo.processInfo.systemUptime
    /// When it lifted, for a lift that arrives late.
    var lifted: TimeInterval?
    override var timestamp: TimeInterval { lifted ?? ProcessInfo.processInfo.systemUptime }
  }

  func finger(on id: String, _ view: KeyboardView) throws -> Finger {
    let f = Finger()
    f.point = try #require(view.layout.keys.first { $0.id == id }).center
    return f
  }

  func balloon(_ view: KeyboardView) throws -> PreviewLayer {
    try #require(view.layer.sublayers?.compactMap { $0 as? PreviewLayer }.first)
  }

  /// The system cuts off what an extension draws above its own view.
  @Test func aTopRowBalloonStaysInsideTheKeyboard() async throws {
    try await shown { view in
      let e = try finger(on: "letters-e", view), balloon = try balloon(view)
      view.touchesBegan([e], with: nil)
      let above = try #require(view.superview).convert(balloon.frame, from: view)
      #expect(above.minY >= 0)
      let letter = try #require(balloon.sublayers?.first).frame
      #expect(letter.minY >= 0 && letter.maxY <= balloon.bounds.maxY)
      view.touchesEnded([e], with: nil)
    }
  }

  @Test func theBalloonStaysAMomentAfterAQuickTap() async throws {
    try await shown { view in
      let e = try finger(on: "letters-e", view), balloon = try balloon(view)
      view.touchesBegan([e], with: nil)
      #expect(!balloon.isHidden)
      view.touchesEnded([e], with: nil)
      #expect(!balloon.isHidden)
      let deadline = ContinuousClock.now + .seconds(5)
      while !balloon.isHidden, .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
      #expect(balloon.isHidden)
    }
  }

  /// A mark typed on the numbers page goes back to the letters at once.
  @Test func theBalloonGoesWithItsPage() async throws {
    try await shown { view in
      let e = try finger(on: "letters-e", view), balloon = try balloon(view)
      view.touchesBegan([e], with: nil)
      view.touchesEnded([e], with: nil)
      view.setLayout(KeyboardLayout(width: 402, page: .numbers))
      #expect(balloon.isHidden)
    }
  }

  @Test func theNextKeyTakesTheBalloonAndKeepsItWhileHeld() async throws {
    try await shown { view in
      let e = try finger(on: "letters-e", view), h = try finger(on: "letters-h", view), balloon = try balloon(view)
      view.touchesBegan([e], with: nil)
      view.touchesEnded([e], with: nil)
      let overE = balloon.frame
      view.touchesBegan([h], with: nil)
      #expect(balloon.frame != overE)
      // the first key's own time runs out meanwhile
      try await Task.sleep(for: .seconds(3 * KeyboardView.balloonHold))
      #expect(!balloon.isHidden)
      view.touchesEnded([h], with: nil)
    }
  }
}
