import XCTest

/// The keyboard's recent dictations (#278): seeded History (V2T_HISTORY, copied for the keyboard with
/// V2T_SEED_RECENT), opened from the keyboard, a tap types one again and a long press copies it.
@MainActor final class KeyboardHistoryUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)["key.\(id)"] }
  func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
  var field: XCUIElement { app.textFields["v2t.try"] }
  var text: String { field.value as? String ?? "" }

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

  func launch(style: String, recording: String? = nil) {
    continueAfterFailure = false
    if let recording { app.launchEnvironment["V2T_PREVIEW_RECORDING"] = recording }
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_RESET_DICTIONARY"] = "1"
    app.launchEnvironment["V2T_HISTORY"] = Self.seed()
    app.launchEnvironment["V2T_SEED_RECENT"] = "1"
    app.launchEnvironment["V2T_PREVIEW_HISTORY"] = style
    app.launch()
    if !app.staticTexts["Done: the v2t keyboard is on."].waitForExistence(timeout: 5) {
      app.terminate()
      allowFullAccess()
      app.launch()
    }
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tap()
    let first = recording == nil ? key("letters-q") : any(recording == "ready" ? "v2t.history" : "v2t.recording.cancel")
    for _ in 0..<8 where !first.waitForExistence(timeout: 8) {
      let intro = app.buttons["Continue"]
      if intro.exists { intro.tap(); continue }
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() } else { field.tap() }
    }
    XCTAssertTrue(first.waitForExistence(timeout: 10), app.debugDescription)
  }

  func open(style: String) {
    if style == "B" { key("mic").press(forDuration: 0.8) } else { any("v2t.history.open").tap() }
    XCTAssertTrue(any("v2t.history.0").waitForExistence(timeout: 3), app.debugDescription)
  }

  func prototype(_ style: String) {
    launch(style: style)
    key("letters-h").tap()
    key("letters-i").tap()
    key("space").tap()
    shot("history-\(style)-1-closed")
    open(style: style)
    shot("history-\(style)-2-open")
    any("v2t.history.0").tap()
    let settled = Date().addingTimeInterval(3)
    while !text.contains("Running ten minutes late"), Date() < settled { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    XCTAssertEqual(text, "Hi Running ten minutes late, start without me and I'll catch up on the notes.")
    XCTAssertFalse(any("v2t.history.0").exists, "the layer stays open after a tap")
    shot("history-\(style)-3-inserted")
  }

  /// After a dictation the keyboard stays ready for the next one (#282): a recent dictation typed from there leaves it
  /// ready.
  func ready(_ style: String) {
    launch(style: style, recording: "ready")
    sleep(1)
    shot("history-\(style)-4-ready")
    if style == "A" {
      any("v2t.history.open").tap()
      XCTAssertTrue(any("v2t.history.0").waitForExistence(timeout: 3))
      return
    }
    any("v2t.history.1").tap()
    XCTAssertTrue(any("v2t.history.dictate").exists, "typing a dictation again left the ready state")
    XCTAssertTrue(text.hasPrefix("Can you send me the slides"), text)
  }

  func testRecordingStrip() {
    launch(style: "A", recording: "listening")
    sleep(2)  // the preview waveform fills
    shot("history-0-recording")
  }

  func testReadyA() { ready("A") }
  func testReadyB() { ready("B") }
  func testReadyC() { ready("C") }

  func testPrototypeA() { prototype("A") }
  func testPrototypeB() { prototype("B") }
  func testPrototypeC() { prototype("C") }
}
