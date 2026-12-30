import XCTest

@MainActor final class LetterTimingTests: XCTestCase {
  private let app = XCUIApplication()
  private var pad: XCUIElement { app.descendants(matching: .any)["pad"].firstMatch }
  private var mode: String { app.buttons["Next"].firstMatch.value as? String ?? "unknown" }

  private func key(_ c: Character, _ keyboard: String) -> XCUIElement {
    if keyboard == "v2t" {
      let id = c == " " ? "key.space" : "key.letters-\(c)"
      return app.descendants(matching: .any)[id].firstMatch
    }
    let keys = app.keyboards.firstMatch.keys
    return c == " " ? keys.matching(identifier: "space").firstMatch : keys.matching(NSPredicate(format: "label ==[c] %@", String(c))).firstMatch
  }

  private func select(_ keyboard: String, exact: String? = nil) throws {
    // Try the host's requested mode first. A globe tap also works on devices that ignore it.
    var visited = Set<String>()
    let strip = app.buttons["v2t.history.keys"].firstMatch  // v2t reopens on its dictation strip when it was left there
    while true {
      let visible = keyboard == "other" ? app.keyboards.firstMatch : key(" ", keyboard)
      if visible.waitForExistence(timeout: Trial.keyboardWait / 3), exact.map({ mode == $0 }) ?? true { return }
      if keyboard == "v2t", strip.exists {
        strip.tap()
        if visible.waitForExistence(timeout: Trial.keyboardWait / 3), exact.map({ mode == $0 }) ?? true { return }
      }
      let current = mode
      guard current != "unknown", visited.insert(current).inserted else { break }
      let globe = app.descendants(matching: .any)["key.globe"].firstMatch
      let button = globe.exists ? globe : app.buttons["Next keyboard"].firstMatch
      guard button.exists else { break }
      button.tap()
    }
    throw Failure.keyboardUnavailable
  }

  private enum Failure: Error { case keyboardUnavailable, noMode, offScreen, synthesis, invalidOutput, noPairedTouches }

  private func run(blocks: Int, count: Int) throws {
    // Let Swift unwind and restore the original input mode even after an XCTest failure.
    continueAfterFailure = true
    app.launch()
    let anyKeyboard = NSPredicate(format: "elementType == %lu OR identifier IN %@", XCUIElement.ElementType.keyboard.rawValue,
                                  ["key.space", "v2t.history.keys"])
    guard app.descendants(matching: .any).matching(anyKeyboard).firstMatch.waitForExistence(timeout: Trial.keyboardWait) else {
      throw Failure.keyboardUnavailable
    }
    let initial = mode
    guard initial != "unknown" else { throw Failure.noMode }
    let kind = String(initial.prefix { $0 != ":" })
    print("Starting keyboard: \(initial)")
    defer {
      app.buttons["Restore"].firstMatch.tap()
      do { try select(kind, exact: initial) }
      catch { XCTFail("Could not restore the starting keyboard") }
    }
    for i in 0..<blocks {
      // iOS can go back to the other keyboard as typing begins. Those letters are dropped and typed again.
      var tries = 0
      while try !typeBlock(i, count) {
        tries += 1
        print("The keyboard changed during block \(i)")
        guard tries < 3 else { throw Failure.keyboardUnavailable }
      }
      app.buttons["Save"].firstMatch.tap()
      guard let lines = pad.value as? String else { throw Failure.invalidOutput }
      let attachment = XCTAttachment(string: lines)
      attachment.name = "block-\(i).jsonl"
      attachment.lifetime = .keepAlways
      add(attachment)
      let rows = try lines.split(separator: "\n").compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
      guard rows.count == Trial.letters.count + 1, rows[0]["block"] as? Int == i,
            rows[0]["initial"] as? String == initial else { throw Failure.invalidOutput }
      let paired = rows.dropFirst().prefix(count).contains { row in
        guard let down = row["down"] as? Double, let up = row["up"] as? Double,
              let changed = row["changed"] as? Double, let shown = row["shown"] as? Double else { return false }
        return down < up && down <= changed && changed <= shown
      }
      if !paired { throw Failure.noPairedTouches }
    }
  }

  // Whether the block's keyboard was still there after the last letter.
  private func typeBlock(_ i: Int, _ count: Int) throws -> Bool {
    app.buttons["Next"].firstMatch.tap()
    let keyboard = Trial.blocks[i].keyboard
    try select(keyboard)
    let rect = pad.frame, screen = app.frame
    guard !rect.isEmpty, screen.contains(rect) else { throw Failure.offScreen }
    let letters = Trial.letters.prefix(count)
    var centres = [Character: CGPoint]()
    for c in Set(letters).sorted() {
      let k = key(c, keyboard)
      guard k.exists else { throw Failure.keyboardUnavailable }
      let f = k.frame
      guard !f.isEmpty, screen.contains(f), !rect.intersects(f) else { throw Failure.offScreen }
      centres[c] = CGPoint(x: f.midX, y: f.midY)
    }
    try type(letters.map { centres[$0]! }, pad: rect)
    return key(" ", keyboard).exists
  }

  func testLetterTiming() throws {
    try run(blocks: Trial.blocks.count, count: Trial.letters.count)
  }

  #if targetEnvironment(simulator)
  func testTwoFingers() throws { try run(blocks: 1, count: 1) }
  #endif

  // XCTest's synchronous record entry point, as in KeyboardFeelUITests. Only the runner uses it.
  private func type(_ points: [CGPoint], pad: CGRect) throws {
    typealias Touch = @convention(c) (NSObject, Selector, CGPoint, Double) -> Unmanaged<NSObject>
    typealias Lift = @convention(c) (NSObject, Selector, Double) -> Void
    typealias Send = @convention(c) (NSObject, Selector, UnsafeMutablePointer<NSError?>?) -> Bool
    func allocate(_ name: String) throws -> NSObject {
      let cls = try XCTUnwrap(NSClassFromString(name) as? NSObject.Type)
      return try XCTUnwrap(cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject)
    }
    let initializer = NSSelectorFromString("initWithName:")
    let begin = NSSelectorFromString("initForTouchAtPoint:offset:"), end = NSSelectorFromString("liftUpAtOffset:")
    let add = NSSelectorFromString("addPointerEventPath:"), send = NSSelectorFromString("synthesizeWithError:")
    for (i, point) in points.enumerated() {
      // One event a letter: XCTest plays a longer one back without the pauses between its touches.
      let raw = try allocate("XCSynthesizedEventRecord")
      guard raw.responds(to: initializer) else { throw Failure.synthesis }
      let record = try XCTUnwrap(raw.perform(initializer, with: "two fingers")?.takeRetainedValue() as? NSObject)
      guard record.responds(to: add), record.responds(to: send) else { throw Failure.synthesis }
      for position in [point, Trial.marker(i, in: pad)] {
        let finger = try allocate("XCPointerEventPath")
        guard finger.responds(to: begin), finger.responds(to: end) else { throw Failure.synthesis }
        let path = unsafeBitCast(finger.method(for: begin), to: Touch.self)(finger, begin, position, 0).takeRetainedValue()
        unsafeBitCast(path.method(for: end), to: Lift.self)(path, end, Trial.hold)
        record.perform(add, with: path)
      }
      var error: NSError?
      guard unsafeBitCast(record.method(for: send), to: Send.self)(record, send, &error) else { throw Failure.synthesis }
      Thread.sleep(forTimeInterval: Trial.interval)  // the last letter's window is as long as its neighbours'
    }
  }
}
