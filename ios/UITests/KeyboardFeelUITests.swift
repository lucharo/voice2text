import XCTest

/// Types the same words on Apple's keyboard and on v2t's at a person's speed, for a screen recording that compares
/// how the two draw a key press (`ios/tools/sim_kb_feel.py`). Skipped unless `TEST_RUNNER_V2T_FEEL_RUN=1`.
@MainActor final class KeyboardFeelUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  /// One finger's press at a point, `at` seconds into the sequence and `down` seconds long.
  struct Press { let point: CGPoint, at: TimeInterval, down: TimeInterval }

  /// Sends a whole sequence as one event record, so its timing is the record's and not XCUITest's wait between taps.
  /// The classes are XCTest's own and private: test code only.
  func perform(_ presses: [Press]) throws {
    typealias Synthesize = @convention(c) (NSObject, Selector, NSObject, UnsafeMutablePointer<NSError?>?) -> Bool
    let recordClass = try XCTUnwrap(NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type)
    let pathClass = try XCTUnwrap(NSClassFromString("XCPointerEventPath") as? NSObject.Type)
    let alloc = NSSelectorFromString("alloc")
    let initRecord = NSSelectorFromString("initWithName:")
    let record = recordClass.perform(alloc).takeUnretainedValue().perform(initRecord, with: "typing").takeUnretainedValue() as! NSObject
    for p in presses {
      typealias InitTouch = @convention(c) (NSObject, Selector, CGPoint, Double) -> NSObject
      typealias Lift = @convention(c) (NSObject, Selector, Double) -> Void
      let sel = NSSelectorFromString("initForTouchAtPoint:offset:"), lift = NSSelectorFromString("liftUpAtOffset:")
      let raw = pathClass.perform(alloc).takeUnretainedValue() as! NSObject
      let path = unsafeBitCast(raw.method(for: sel), to: InitTouch.self)(raw, sel, p.point, p.at)
      unsafeBitCast(path.method(for: lift), to: Lift.self)(path, lift, p.at + p.down)
      record.perform(NSSelectorFromString("addPointerEventPath:"), with: path)
    }
    let synth = NSSelectorFromString("synthesizeWithError:")
    var error: NSError?
    let ok = unsafeBitCast(record.method(for: synth), to: (@convention(c) (NSObject, Selector, UnsafeMutablePointer<NSError?>?) -> Bool).self)(record, synth, &error)
    XCTAssertTrue(ok, error?.localizedDescription ?? "the presses were not sent")
  }

  func testSameWordsOnBothKeyboards() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["V2T_FEEL_RUN"] == "1", "for a recording only")
    continueAfterFailure = false
    app.launch()
    if !keyboardIsOn(app, timeout: 5) {
      app.terminate()
      allowFullAccess()
      app.launch()
    }
    print("FEEL screen \(app.frame.width)")
    let words = "hello there friend "
    // each keyboard starts on an empty field, with its capital waiting; each key's centre is read before the typing
    let field = openField()
    try run(words, on: try frames(of: words) { app.descendants(matching: .any)[$0 == " " ? "key.space" : "key.letters-\($0)"].firstMatch },
            named: "v2t", field: field)
    app.terminate()
    app.launch()
    _ = openField()
    leaveV2TKeyboard(app)
    let apple = app.keyboards.firstMatch
    XCTAssertTrue(apple.keys["space"].firstMatch.waitForExistence(timeout: 10), app.debugDescription)
    try run(words, on: try frames(of: words) { c in
      c == " " ? apple.keys["space"].firstMatch : apple.keys.matching(NSPredicate(format: "label ==[c] %@", String(c))).firstMatch
    }, named: "apple", field: field)
    app.buttons["Next keyboard"].firstMatch.tap()  // back to v2t for the next run
  }

  /// The Try it field with v2t's keyboard up.
  func openField() -> XCUIElement {
    let field = app.textFields["v2t.try"]
    XCTAssertTrue(field.waitForExistence(timeout: 20))
    v2tKeyboard(on: field, in: app)
    return field
  }

  /// Each letter's key on screen.
  func frames(of words: String, key: (Character) -> XCUIElement) throws -> [Character: CGRect] {
    let screen = app.frame
    return Dictionary(uniqueKeysWithValues: try Set(words + "zv").map { c in
      let f = key(c).frame
      // a Simulator that has seen the Mac's keyboard keeps its own below the screen: sim_kb_feel.py clears that
      return (c, try XCTUnwrap(screen.contains(f) && !f.isEmpty ? f : nil, "the \(c) key is at \(f), off the screen"))
    })
  }

  /// The words at 62 ms down for each key, the median of real typing, then E held for longer and longer. The lines it
  /// prints tell sim_kb_feel.py where to look in the recording, and when.
  func run(_ words: String, on keys: [Character: CGRect], named name: String, field: XCUIElement) throws {
    func press(_ c: Character, at: TimeInterval, down: TimeInterval) -> Press {
      Press(point: CGPoint(x: keys[c]!.midX, y: keys[c]!.midY), at: at, down: down)
    }
    let e = keys["e"]!.insetBy(dx: 2, dy: 2), row = keys["z"]!.union(keys["v"]!)
    sleep(2)  // sim_kb_feel.py knows the recording's start to within 2 s, so nothing else may move that near
    print("FEEL start \(name) \(Date().timeIntervalSince1970)")
    try perform(words.enumerated().map { i, c in press(c, at: 0.2 + Double(i) * 0.2, down: 0.062) })
    sleep(1)
    XCTAssertEqual(field.value as? String, "Hello there friend ")
    for down in [0.03, 0.062, 0.12, 0.25] {
      try perform([press("e", at: 0, down: down)])
      sleep(1)
    }
    print("FEEL end \(name) \(Date().timeIntervalSince1970)")
    sleep(2)
    let text = CGRect(x: field.frame.minX, y: field.frame.minY, width: 300, height: 30)
    for (what, r) in [("key", e), ("letters", row), ("text", text)] {
      print("FEEL region \(name) \(what) \(r.minX) \(r.minY) \(r.width) \(r.height)")
    }
  }
}
