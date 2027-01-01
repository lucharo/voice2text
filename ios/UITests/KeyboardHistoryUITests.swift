import XCTest

/// The keyboard's recent dictations (#278): seeded History (V2T_HISTORY, copied for the keyboard with
/// V2T_SEED_RECENT), opened from the bar's clock; a tap types one again and a long press copies it.
@MainActor final class KeyboardHistoryUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)["key.\(id)"] }
  func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
  var field: XCUIElement { app.textFields["v2t.try"] }
  /// What the field holds; an empty field reports its placeholder as its value.
  var text: String { (field.value as? String).flatMap { $0 == field.placeholderValue ? nil : $0 } ?? "" }

  /// Eight dictations of different lengths over the last ten days, dated from now so the keyboard's times read as
  /// they would on a phone.
  static func seed(now: Date = Date()) -> String {
    let iso = ISO8601DateFormatter()
    func d(_ minutesAgo: Double) -> String { iso.string(from: now.addingTimeInterval(-minutesAgo * 60)) }
    let rows: [(String, String?, Double, String)] = [
      ("Running ten minutes late, start without me and I'll catch up on the notes.",
       "running ten minutes late start without me and I'll catch up on the notes", 3, "en"),
      ("Can you send me the slides from this morning? I want to reuse the chart on page four.", nil, 26, "en"),
      ("Buy oat milk, coffee filters and batteries for the kitchen scale.",
       "buy oat milk coffee filters and um batteries for the kitchen scale", 130, "en"),
      ("Thanks for the intro. Happy to chat next week: Tuesday or Wednesday afternoon works best for me.",
       "thanks for the intro uh happy to chat next week Tuesday or Wednesday afternoon works best for me", 60 * 22, "en"),
      ("Llego el viernes por la noche. ¿Cenamos el sábado?", "llego el viernes por la noche cenamos el sábado", 60 * 50, "es"),
      ("I went to the market on Saturday and they had run out of the good tomatoes again, so I bought peppers instead and made a stew that lasted the whole week.",
       "I went to the market on Saturday and um they had run out of the good tomatoes again so I bought peppers instead and made a stew that lasted the whole week", 60 * 75, "en"),
      ("Remind me to send the invoice to Marta on Friday and to ask whether the meeting moved to Thursday.", nil, 60 * 24 * 5, "en"),
      ("Book the physio for the week after next, mornings only.", nil, 60 * 24 * 10, "en"),
    ]
    let items = rows.enumerated().map { i, r -> [String: Any] in
      var o: [String: Any] = ["id": String(format: "6F1C2A10-0000-4000-8000-%012d", i + 1), "text": r.0, "date": d(r.2), "language": r.3]
      if let heard = r.1 { o["heard"] = heard }
      return o
    }
    return String(data: try! JSONSerialization.data(withJSONObject: items), encoding: .utf8)!
  }

  func launch(recording: String? = nil) {
    continueAfterFailure = false
    if let recording { app.launchEnvironment["V2T_PREVIEW_RECORDING"] = recording }
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_RESET_DICTIONARY"] = "1"
    app.launchEnvironment["V2T_HISTORY"] = Self.seed()
    app.launchEnvironment["V2T_SEED_RECENT"] = "1"
    app.launch()
    if !keyboardIsOn(app, timeout: 5) {  // a fresh Simulator clone has not added the keyboard yet
      app.terminate()
      allowFullAccess()
      app.launch()
    }
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tap()
    let first = recording == nil ? key("letters-q") : any(recording == "ready" ? "v2t.history.dictate" : "v2t.recording.cancel")
    for _ in 0..<8 where !first.waitForExistence(timeout: 8) {
      let intro = app.buttons["Continue"]
      if intro.exists { intro.tap(); continue }
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() } else { field.tap() }
    }
    XCTAssertTrue(first.waitForExistence(timeout: 10), app.debugDescription)
  }

  func waitForText(_ prefix: String) {
    let settled = Date().addingTimeInterval(3)
    while !text.contains(prefix), Date() < settled { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
  }

  /// The bar's clock opens the recent dictations over the bar and the keys, newest first; a tap types one and goes
  /// back to the letters.
  func testClockOpensRecentDictationsAndATapTypesOne() {
    launch()
    key("letters-h").tap()
    key("letters-i").tap()
    key("space").tap()
    shot("history-3-bar")
    any("v2t.history.open").tap()
    let newest = any("v2t.history.0")
    XCTAssertTrue(newest.waitForExistence(timeout: 3), app.debugDescription)
    XCTAssertEqual(newest.label, "Running ten minutes late, start without me and I'll catch up on the notes.")
    XCTAssertFalse(key("letters-q").exists && key("letters-q").isHittable, "the keys show under the list")
    shot("history-1-open")
    newest.tap()
    waitForText("Running ten minutes late")
    XCTAssertEqual(text, "Hi Running ten minutes late, start without me and I'll catch up on the notes.")
    XCTAssertFalse(any("v2t.history.0").exists, "the list stays open after a tap")
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 3) && key("letters-q").isHittable)
  }

  /// A long press copies a dictation instead of typing it; ✕ and the
  /// keyboard key each leave the list without typing.
  func testHoldCopiesAndBothWaysOutTypeNothing() {
    launch()
    any("v2t.history.open").tap()
    let second = any("v2t.history.1")
    XCTAssertTrue(second.waitForExistence(timeout: 3), app.debugDescription)
    second.press(forDuration: 0.8)
    // Match both in one snapshot: the notice can fade between checking existence and reading its label.
    let copied = app.staticTexts.matching(NSPredicate(format: "identifier == 'v2t.notice' AND label == 'Copied'")).firstMatch
    XCTAssertTrue(copied.exists || copied.waitForExistence(timeout: 2), app.debugDescription)
    XCTAssertEqual(text, "", "a long press typed the dictation")
    for exit in ["v2t.history.close", "v2t.history.keys"] {
      let clock = any("v2t.history.open")
      let shown = Date().addingTimeInterval(5)  // the bar's notice hides the clock until it fades
      while !(clock.exists && clock.isHittable), Date() < shown { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
      clock.tap()
      XCTAssertTrue(any(exit).waitForExistence(timeout: 3), app.debugDescription)
      any(exit).tap()
      XCTAssertFalse(any("v2t.history.0").exists, "\(exit) did not close the list")
      XCTAssertTrue(key("letters-q").waitForExistence(timeout: 3) && key("letters-q").isHittable, "\(exit): no letters")
    }
    // from the numbers, ✕ goes back to them and the keyboard key to the letters
    key("page").tap()
    XCTAssertTrue(key("numbers-1").waitForExistence(timeout: 3))
    any("v2t.history.open").tap()
    any("v2t.history.close").tap()
    XCTAssertTrue(key("numbers-1").waitForExistence(timeout: 3) && key("numbers-1").isHittable, "✕ left the numbers")
    any("v2t.history.open").tap()
    any("v2t.history.keys").tap()
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 3) && key("letters-q").isHittable, "the keyboard key kept the numbers")
    XCTAssertEqual(text, "")
    // the test runner may not read the pasteboard, so paste it into the field the way a person would
    field.press(forDuration: 1)
    let paste = app.menuItems["Paste"]
    XCTAssertTrue(paste.waitForExistence(timeout: 3), app.debugDescription)
    paste.tap()
    waitForText("Can you send me the slides")
    XCTAssertEqual(text, "Can you send me the slides from this morning? I want to reuse the chart on page four.")
  }

  /// After a dictation the keyboard stays ready for the next one (#282): the time it took, a clock for the recent
  /// dictations, the mic to dictate again. ✕ in the list, and typing one from it, go back to that strip; the keyboard
  /// key brings the letters back.
  func testReadyStripAfterADictation() {
    launch(recording: "ready")
    let status = app.staticTexts["v2t.history.status"]
    XCTAssertTrue(status.waitForExistence(timeout: 3))
    XCTAssertEqual(status.label, "Done in 1.4 s")
    XCTAssertFalse(key("letters-q").exists && key("letters-q").isHittable, "the letters show under the ready strip")
    shot("history-2-ready")
    any("v2t.history.open").tap()
    XCTAssertTrue(any("v2t.history.1").waitForExistence(timeout: 3), app.debugDescription)
    any("v2t.history.close").tap()
    XCTAssertTrue(any("v2t.history.dictate").waitForExistence(timeout: 3), "✕ did not go back to the ready strip")
    XCTAssertEqual(app.staticTexts["v2t.history.status"].label, "Done in 1.4 s")
    any("v2t.history.open").tap()
    any("v2t.history.1").tap()
    waitForText("Can you send me the slides")
    XCTAssertEqual(text, "Can you send me the slides from this morning? I want to reuse the chart on page four.")
    XCTAssertTrue(any("v2t.history.dictate").waitForExistence(timeout: 3), "typing a dictation again left the ready strip")
    any("v2t.history.keys").tap()
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 3) && key("letters-q").isHittable)
    XCTAssertFalse(any("v2t.history.dictate").exists, "the ready strip stayed over the letters")
  }

  /// The iPhone's recording strip (#282): ✕ and ✓ as icons, and the microphone's name beside the waveform.
  func testRecordingStrip() {
    launch(recording: "listening")
    sleep(2)  // the preview waveform fills
    XCTAssertEqual(any("v2t.recording.cancel").label, "Cancel")
    shot("history-0-recording")
  }
}
