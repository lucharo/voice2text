import XCTest

/// The keyboard's timing run on a phone (`ios/tools/phone_kb_timing.sh`): types the typing exercise's ten
/// sentences with the v2t keyboard so the debug log records each key's `kt` and `drawn` lines, after starting and
/// cancelling three dictations for the `dictation-state` lines (their History goes to a file of the run's own), and
/// after that swipes 30 words in the Try it field for the `swipe` lines' decode time and iOS's estimate of lift to screen. Unlike `TypingExerciseUITests` it resets nothing (not the
/// dictionary, the learned words, the layout or the log), since it runs on the owner's own phone. Skipped unless
/// the runner sets `TEST_RUNNER_V2T_TIMING_RUN=1`.
@MainActor final class PhoneTimingUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)["key.\(id)"] }
  var sentence: String { app.staticTexts["v2t.exercise.sentence"].label.replacingOccurrences(of: "Type: ", with: "") }

  func testTypingExerciseAndOneDictation() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["V2T_TIMING_RUN"] == "1", "a phone timing run only")
    continueAfterFailure = false
    app.launchEnvironment["V2T_EXERCISE_LANGUAGES"] = "en"  // the Spanish sentences need accents from a long press
    app.launchEnvironment["V2T_TIMING_RUN"] = "1"  // the log goes off after the run only if this run turned it on
    app.launchEnvironment["V2T_HISTORY"] = "[]"  // the cancelled dictations go to a History file of the run's own
    app.launch()
    // the mic session warm, so the keyboard's mic key records in place rather than opening the app
    openSettings(app)
    let warm = app.switches["v2t.warm"].firstMatch
    reveal(warm, in: app)
    func isOn() -> Bool { "\(warm.value ?? "")" == "1" }
    for _ in 0..<3 where warm.exists && !isOn() {
      warm.switches.firstMatch.exists ? warm.switches.firstMatch.tap() : warm.tap()
      let until = Date().addingTimeInterval(3)
      while !isOn(), Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
    }
    openDeveloper(app)
    let link = app.buttons["settings.typingExercise"]
    reveal(link, in: app)
    XCTAssertTrue(link.waitForExistence(timeout: 10), app.debugDescription)
    link.tap()
    XCTAssertTrue(app.staticTexts["v2t.exercise.sentence"].waitForExistence(timeout: 10))
    for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 3) {
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() }
    }
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 10), "the v2t keyboard did not come up")
    // three dictations from the keyboard's mic key, each cancelled: the mic key to the recording panel. A tap while
    // the last cancelled one is still finishing is ignored, so it waits and tries again rather than stopping short
    var dictations = 0
    for _ in 0..<8 where dictations < 3 {
      let mic = key("mic"), cancel = app.descendants(matching: .any)["v2t.recording.cancel"]
      guard mic.waitForExistence(timeout: 10), mic.isHittable else { break }
      mic.tap()
      guard cancel.waitForExistence(timeout: 5) else {
        // the session was not warm after all: the app's hand-off screen; stop there and bring the keyboard back
        let stay = app.buttons["Stop and stay here"]
        if stay.exists {
          stay.tap()
          app.textFields["v2t.exercise.field"].tap()
          _ = key("letters-q").waitForExistence(timeout: 10)
          break
        }
        sleep(2)  // still busy with the last one
        continue
      }
      sleep(1)
      shot("phone-recording")
      cancel.tap()
      dictations += 1
      _ = key("letters-q").waitForExistence(timeout: 10)
      sleep(2)
    }
    // the report counts them (mic key to recording panel, n); fewer than three is said there, not failed here
    if dictations < 3 { print("PhoneTimingUITests: \(dictations) of 3 dictations measured") }
    for _ in 1...10 {
      for ch in sentence {
        if ch == " " { key("space").tap(); continue }
        if ch.isLetter {
          if !key("letters-q").exists { key("page").tap() }
          let k = key("letters-\(ch.lowercased())")
          if ch.isUppercase, k.label == k.label.lowercased() { key("shift").tap() }
          k.tap()
        } else {
          if !key("numbers-\(ch)").exists { key("page").tap() }
          key("numbers-\(ch)").tap()
        }
      }
      if app.staticTexts["v2t.exercise.progress"].label == "Sentence 1 of 10" { shot("phone-typing") }
      app.buttons["v2t.exercise.next"].tap()
    }
    XCTAssertTrue(app.descendants(matching: .any)["v2t.exercise.summary"].waitForExistence(timeout: 10))
    // back on the home page, then 30 swipes, straight from a word's first key to its last, in the Try it field
    // (XCUITest drags in a line only)
    app.navigationBars.buttons.firstMatch.tap()
    openTab(app, "Try")
    let field = app.textFields["v2t.try"]
    reveal(field, in: app)
    if field.waitForExistence(timeout: 10) {
      field.tap()
      for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 3) {
        let globe = app.buttons["Next keyboard"]
        if globe.exists { globe.tap() }
      }
      let ends: [(Character, Character)] = [("t", "o"), ("h", "e"), ("a", "l"), ("w", "d"), ("q", "p"), ("s", "y"), ("m", "e"), ("g", "t"),
                                            ("d", "n"), ("b", "t"), ("c", "l"), ("f", "r"), ("y", "u"), ("k", "w"), ("p", "s")]
      for (a, b) in ends + ends where key("letters-\(a)").exists && key("letters-\(b)").exists {
        let start = key("letters-\(a)").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = key("letters-\(b)").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: 600, thenHoldForDuration: 0.05)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
      }
    }
    sleep(2)  // the keyboard writes what it holds within a second
  }
}
