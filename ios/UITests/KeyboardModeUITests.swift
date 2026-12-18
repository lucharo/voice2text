import XCTest

/// The keyboard opens as it was left (#375): the small dictation strip once it has shown, the letters once the
/// strip's keyboard key brought them back. The bar's waveform shrinks the letters to the strip.
@MainActor final class KeyboardModeUITests: XCTestCase {
  var app = XCUIApplication.v2t()

  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
  var field: XCUIElement { app.textFields["v2t.try"] }
  var letters: XCUIElement { key("key.letters-q") }
  var dictate: XCUIElement { key("v2t.history.dictate") }

  /// Starts the app afresh and taps the field, so the keyboard opens anew.
  func open(env: [String: String] = [:]) {
    app.terminate()
    app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment.removeValue(forKey: "V2T_KEYBOARD_OPENS_ON_LETTERS")  // this test checks what is remembered
    for (k, v) in env { app.launchEnvironment[k] = v }
    app.launch()
    if !keyboardIsOn(app, timeout: 5) {  // a fresh Simulator clone has not added the keyboard yet
      app.terminate()
      allowFullAccess()
      app.launch()
    }
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tap()
    for _ in 0..<8 where !(letters.waitForExistence(timeout: 4) || dictate.exists) {
      let intro = app.buttons["Continue"]
      if intro.exists { intro.tap(); continue }
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() } else { field.tap() }
    }
  }

  func testOpensAsItWasLeft() {
    continueAfterFailure = false
    open(env: ["V2T_PREVIEW_RECORDING": "ready"])  // the strip as it stays after a dictation
    XCTAssertTrue(dictate.waitForExistence(timeout: 10), app.debugDescription)

    open()
    XCTAssertTrue(dictate.waitForExistence(timeout: 10), "the keyboard did not open on the dictation strip")
    XCTAssertEqual(app.staticTexts["v2t.history.status"].label, "Ready to dictate")
    shot("mode-opens-as-strip")

    key("v2t.history.keys").tap()
    XCTAssertTrue(letters.waitForExistence(timeout: 3))
    open()
    XCTAssertTrue(letters.waitForExistence(timeout: 10), "the keyboard did not open on the letters")
    XCTAssertFalse(dictate.exists, "the strip came back after the letters were picked")
    shot("mode-opens-as-letters")
    key("v2t.bar.strip").tap()
    XCTAssertTrue(dictate.waitForExistence(timeout: 3), "the bar's waveform did not shrink the keyboard to the strip")
    shot("mode-strip-from-bar")
  }
}
