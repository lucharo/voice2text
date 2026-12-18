import XCTest

/// The French keyboard: QWERTY, as every v2t language for now, named in French (#381).
@MainActor final class FrenchKeyboardUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)["key.\(id)"] }

  /// Opens v2t's keyboard in the Try it field with `language`'s keys.
  func showKeyboard(_ language: String) {
    continueAfterFailure = false
    app.launchEnvironment["V2T_LAYOUT"] = language
    app.launchEnvironment["V2T_LANGUAGES"] = language
    app.launch()
    // a fresh Simulator clone has not added the keyboard yet: add it once, as KeyboardUITests does
    if !keyboardIsOn(app, timeout: 5) {
      app.terminate()
      allowFullAccess()
      app.launch()
    }
    _ = modelReady(app).waitForExistence(timeout: 120)
    let field = app.textFields["v2t.try"]
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tap()
    for _ in 0..<8 where !key("letters-q").waitForExistence(timeout: 3) {
      let globe = app.buttons["Next keyboard"].firstMatch
      if globe.exists, globe.isHittable { globe.tap() } else { sleep(2) }
    }
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 10), app.debugDescription)
    expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: key("letters-q"))
    waitForExpectations(timeout: 15)
    sleep(1)  // the end of the slide-in
  }

  func suggestion(_ word: String) -> XCUIElement {
    app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'v2t.suggestion.' AND label ==[c] %@", word)).firstMatch
  }

  /// French is QWERTY like every language, with its own key names, and suggests French words.
  func testFrenchIsQwertyWithItsOwnNames() {
    showKeyboard("fr")
    XCTAssertEqual(key("letters-q").frame.minY, key("letters-w").frame.minY, "q and w share the top row")
    XCTAssertGreaterThan(key("letters-a").frame.minY, key("letters-q").frame.minY, "a is on the middle row")
    XCTAssertEqual(key("return").label, "retour", "the return key in French")
    for ch in "bonj" { key("letters-\(ch)").tap() }
    XCTAssertTrue(suggestion("bonjour").waitForExistence(timeout: 5), "French suggestions (Bonjour at the start of the field)")
    shot("keyboard-fr")
  }
}
