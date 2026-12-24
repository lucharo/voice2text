import Testing
import UIKit
import V2TKeyboardCore

/// Only the touch and its hit view stand in for UIKit; use the keyboard's real observer and key bookkeeping.
@MainActor struct StrayTouchLogTests {
  private final class Finger: UITouch {
    weak var hit: UIView?
    override var view: UIView? { hit }
    override func location(in view: UIView?) -> CGPoint { CGPoint(x: 20, y: 20) }
    var time = 0.0, size: CGFloat = 0
    override var timestamp: TimeInterval { time }
    override var majorRadius: CGFloat { size }
  }

  @Test func eachTouchIsReportedOnceWithItsLargestContactAndWhetherTheKeysGotIt() {
    let keys = KeyboardView(layout: KeyboardLayout(width: 402)), bar = UIView(), event = UIEvent()
    let watcher = StrayTouchLog(target: nil, action: nil)
    watcher.keys = keys
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let log = KeyboardDebugLog(directory: dir)
    defer {
      keys.frameBoost.stop()
      log.flush(wait: true)
      try? FileManager.default.removeItem(at: dir)
    }
    keys.debugLog = log
    log.start(until: .distantFuture)
    var seen: [String] = []
    watcher.onTouch = { seen.append("\(Int(($0.ended - $0.began) * 1000)) ms, \($0.radius) pt, cancelled \($0.cancelled), reached \($0.reached.map(String.init) ?? "nil")") }

    func tap(on view: UIView, sizes: [CGFloat], keysGetIt: Bool, cancelled: Bool) {
      let finger = Finger()
      finger.hit = view
      finger.size = sizes[0]
      watcher.touchesBegan([finger], with: event)
      if keysGetIt { keys.touchesBegan([finger], with: nil) }
      for size in sizes.dropFirst() { finger.size = size; watcher.touchesMoved([finger], with: event) }
      finger.time = 0.25
      cancelled ? watcher.touchesCancelled([finger], with: event) : watcher.touchesEnded([finger], with: event)
      if keysGetIt { keys.touchesCancelled([finger], with: nil) }
    }
    tap(on: keys, sizes: [8, 21, 12], keysGetIt: true, cancelled: false)
    tap(on: keys, sizes: [5], keysGetIt: false, cancelled: true)
    tap(on: bar, sizes: [9], keysGetIt: false, cancelled: false)
    #expect(seen == ["250 ms, 21.0 pt, cancelled false, reached true", "250 ms, 5.0 pt, cancelled true, reached false",
                     "250 ms, 9.0 pt, cancelled false, reached nil"])
  }

  @Test func onlyAnActiveLogTracksArrivalsOrWaitsForMissingStarts() async throws {
    let keys = KeyboardView(layout: KeyboardLayout(width: 402))
    let watcher = StrayTouchLog(target: nil, action: nil)
    watcher.keys = keys
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let generation = InMemoryClearGeneration()
    let log = KeyboardDebugLog(directory: dir, generation: generation)
    defer {
      keys.frameBoost.stop()
      log.flush(wait: true)
      try? FileManager.default.removeItem(at: dir)
    }
    let event = UIEvent()
    let tap = Finger()
    tap.hit = keys
    #expect(!watcher.gestureRecognizer(watcher, shouldReceive: tap))
    keys.touchesBegan([tap], with: nil)
    keys.touchesCancelled([tap], with: nil)
    #expect(!keys.took(tap))

    keys.debugLog = log
    log.start(until: .distantFuture)
    #expect(watcher.gestureRecognizer(watcher, shouldReceive: tap))
    keys.touchesBegan([tap], with: nil)
    watcher.touchesEnded([tap], with: event)
    keys.touchesCancelled([tap], with: nil)
    #expect(!keys.took(tap))  // already consumed, not waiting on a timer

    var lost: [Int] = []
    watcher.onLost = { _, _, _, g in lost.append(g) }
    log.suspend(true)
    #expect(!watcher.gestureRecognizer(watcher, shouldReceive: tap))
    watcher.touchesEnded([tap], with: event)  // the field changed after the start
    log.suspend(false)
    let delayed = Finger()
    delayed.hit = keys
    watcher.touchesEnded([delayed], with: event)
    keys.touchesBegan([delayed], with: nil)  // delivered after the observer saw the end
    keys.touchesCancelled([delayed], with: nil)
    generation.advance(to: 1)
    let missing = Finger()
    missing.hit = keys
    watcher.touchesCancelled([missing], with: event)
    generation.advance(to: 2)
    // Queue a marker behind the observer's rechecks on the same queue, not a guessed sleep.
    await withCheckedContinuation { done in
      DispatchQueue.main.asyncAfter(deadline: .now() + StrayTouchLog.settle) { done.resume() }
    }
    #expect(lost == [1])  // only the missing start, with the generation before Clear
    #expect(!keys.took(delayed))
  }
}
