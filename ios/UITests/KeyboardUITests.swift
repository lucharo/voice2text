import XCTest

/// Drives the real v2t keyboard in the simulator through synthesized touches (XCUITest taps and drags land
/// in the keyboard's touch handlers), and keeps full-resolution screenshots as attachments.
@MainActor final class KeyboardUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  func launch(layout: String = "en") {
    continueAfterFailure = false
    app.launchEnvironment["V2T_LAYOUT"] = layout
    app.launchEnvironment["V2T_RESET_DICTIONARY"] = "1"
    app.launch()
    // a fresh Simulator clone has not added the keyboard yet: add it once, as MicrophoneUITests does
    if !keyboardIsOn(app, timeout: 5) {
      app.terminate()
      allowFullAccess()
      app.launch()
    }
    // the setup list changes height as the model row goes from Preparing to Ready; tapping Try it before then
    // can land on the row that moved under it
    _ = modelReady(app).waitForExistence(timeout: 120)
  }

  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)["key.\(id)"] }
  var field: XCUIElement { app.textFields["v2t.try"] }
  var text: String { field.value as? String ?? "" }

  /// The field's text once `done` holds, or after 3 s: the host app applies the keyboard's edits asynchronously,
  /// so a read straight after a gesture can come before its edit (#291: the long-press accent landed 0.16 s later).
  func settledText(until done: (String) -> Bool) -> String {
    let deadline = Date().addingTimeInterval(3)
    while !done(text), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    return text
  }

  func showKeyboard() {
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tap()
    // the simulator may start on Apple's keyboard: switch to v2t with the globe key, as a user would
    for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 3) {
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() }
    }
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 10), app.debugDescription)
  }

  /// Taps keys for `s`: letters by their key, " " as space, "." from the numbers page.
  func type(_ s: String, page: String = "letters") {
    for ch in s {
      switch ch {
      case " ": key("space").tap()
      default: key("\(page)-\(String(ch).lowercased())").tap()
      }
    }
  }

  func suggestion(_ word: String) -> XCUIElement {
    app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'v2t.suggestion.' AND label == %@", word)).firstMatch
  }

  func testTypingCapitalisesAutocorrectsAndSuggests() {
    launch()
    showKeyboard()
    shot("01-keyboard-empty-field")
    type("teh ")
    XCTAssertEqual(text, "The ")
    type("keyb")
    XCTAssertTrue(suggestion("keyboard").waitForExistence(timeout: 3))
    shot("02-suggestions-while-typing")
    suggestion("keyboard").tap()
    XCTAssertEqual(text, "The keyboard ")
    key("page").tap()
    key("numbers-.").tap()
    XCTAssertEqual(text, "The keyboard. ")
    shot("03-after-suggestion-and-full-stop")
  }

  func testSpaceAndApostropheReturnToLettersWithCurrentSuggestions() {
    launch()
    showKeyboard()
    key("page").tap()
    key("numbers-2").tap()
    XCTAssertTrue(key("numbers-3").exists)
    key("space").tap()
    XCTAssertTrue(key("letters-d").waitForExistence(timeout: 3))
    type("don")
    key("page").tap()
    key("symbols").tap()
    key("symbols-'").tap()
    XCTAssertTrue(key("letters-t").waitForExistence(timeout: 3))
    XCTAssertEqual(settledText { $0 == "2 don'" }, "2 don'")
    let completion = suggestion("don't")
    XCTAssertTrue(completion.waitForExistence(timeout: 3))
    completion.tap()
    XCTAssertEqual(settledText { $0 == "2 don't " }, "2 don't ")
  }

  /// As on Apple's keyboard: hold 123, slide to a mark and let go; slide off return to call it off.
  func testSlidingOffAKeyTypesWhatItLiftsOverOrNothing() {
    launch()
    showKeyboard()
    type("ok")
    func middle(_ e: XCUIElement) -> XCUICoordinate { e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }
    let g = key("letters-g").coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))  // its middle is between ( and )
    middle(key("page")).press(forDuration: 0.2, thenDragTo: g, withVelocity: .default, thenHoldForDuration: 0.2)
    XCTAssertEqual(settledText { $0 == "Ok)" }, "Ok)")
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 3), "the letters did not come back")
    middle(key("return")).press(forDuration: 0.2, thenDragTo: middle(field), withVelocity: .default, thenHoldForDuration: 0.2)
    type("a")  // had return or the slide typed anything, it would sit before this
    XCTAssertEqual(settledText { $0.hasSuffix("a") }, "Ok)a")
  }

  func testAnAddressAndANumberFieldHaveTheirOwnKeys() {
    app.launchEnvironment["V2T_TRY_KEYBOARD"] = "web"
    launch()
    showKeyboard()
    XCTAssertFalse(key("space").exists)
    shot("web-field")
    type("a/")
    XCTAssertEqual(settledText { $0 == "a/" }, "a/")
    app.terminate()
    app.launchEnvironment["V2T_TRY_KEYBOARD"] = "email"
    app.launch()
    showKeyboard()
    type("a@")
    key("letters-.").press(forDuration: 1)  // the domains, the first one under the finger
    XCTAssertEqual(settledText { $0.hasPrefix("a@.") }, Locale.current.region?.identifier == "GB" ? "a@.co.uk" : "a@.com")
    shot("email-field")
    app.terminate()
    app.launchEnvironment["V2T_TRY_KEYBOARD"] = "decimal"
    app.launch()
    field.tap()
    XCTAssertTrue(key("numbers-5").waitForExistence(timeout: 10))
    XCTAssertFalse(key("mic").exists)
    XCTAssertFalse(app.buttons["v2t.history.open"].exists, "the suggestion bar shows above the number pad")
    shot("decimal-field")
    type("50", page: "numbers")
    XCTAssertEqual(settledText { $0 == "50" }, "50")
  }

  /// The Dictionary tab's search field, which takes return only once it has text.
  func testReturnInASearchFieldWaitsForText() {
    launch()
    app.tabBars.buttons["Dictionary"].tap()
    let search = app.searchFields.firstMatch
    if !search.waitForExistence(timeout: 3) { app.swipeDown() }
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    search.tap()
    for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 3) {
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() }
    }
    XCTAssertEqual(key("return").label, "search")
    XCTAssertFalse(key("return").isEnabled)
    shot("search-field-empty")
    type("a")
    XCTAssertTrue(key("return").wait(for: \.isEnabled, toEqual: true, timeout: 5))
    shot("search-field-typed")
    key("delete").tap()
    XCTAssertTrue(key("return").wait(for: \.isEnabled, toEqual: false, timeout: 5))
  }

  func testDeleteAfterAutocorrectOffersTheOriginalBack() {
    launch()
    showKeyboard()
    type("teh ")
    XCTAssertEqual(text, "The ")
    key("delete").tap()
    XCTAssertEqual(text, "The")
    XCTAssertTrue(suggestion("“Teh”").waitForExistence(timeout: 3))
    shot("04-revert-offer")
    suggestion("“Teh”").tap()
    XCTAssertEqual(settledText { $0 == "Teh " }, "Teh ")
  }

  func testKeepingAWordNoListKnowsSaysItWentIntoTheDictionary() {
    launch()
    showKeyboard()
    type("the marimo")
    XCTAssertTrue(suggestion("“marimo”").waitForExistence(timeout: 3))
    suggestion("“marimo”").tap()
    let notice = app.staticTexts["v2t.notice"]
    XCTAssertTrue(notice.waitForExistence(timeout: 3))
    XCTAssertEqual(notice.label, "Added “marimo” to your dictionary")
    shot("04b-added-to-dictionary")
    // the next key brings the suggestions back
    type("a")
    XCTAssertTrue(suggestion("“a”").waitForExistence(timeout: 3) || suggestion("a").waitForExistence(timeout: 1))
    XCTAssertFalse(notice.exists)
  }

  /// Without Full Access iOS keeps the keyboard from the microphone and from v2t: the mic key says so.
  func testTheMicKeySaysItNeedsFullAccess() {
    addTeardownBlock { @MainActor in self.allowFullAccess() }  // every other keyboard test needs it, whatever happens here
    continueAfterFailure = false
    allowFullAccess(false)  // adds the keyboard first where it is missing
    app.launch()  // not launch(), which turns Full Access on for a keyboard that never had it
    showKeyboard()
    key("mic").tap()
    let notice = app.staticTexts["v2t.notice"]
    XCTAssertTrue(notice.waitForExistence(timeout: 3), app.debugDescription)
    XCTAssertEqual(notice.label, "Allow Full Access in Settings to dictate")
    shot("04c-mic-needs-full-access")
  }

  func testOneFingerSwipeTypesAWord() {
    launch()
    showKeyboard()
    // a straight drag from t to o: XCUITest can only draw straight lines, so this is "to"-shaped
    let start = key("letters-t").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    let end = key("letters-o").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    start.press(forDuration: 0.05, thenDragTo: end, withVelocity: 600, thenHoldForDuration: 0.05)
    XCTAssertEqual(settledText { !$0.isEmpty }, "To")
    shot("05-after-swipe")
  }

  /// Holding a letter opens its accents, and holding space turns it into a trackpad (#140 moved both onto
  /// the touch arbiter).
  func testLongPressAccentAndSpaceTrackpad() {
    launch()
    showKeyboard()
    type("a")
    // hold e, then slide one key right: the row is e, è, é…
    let e = key("letters-e")
    let from = e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    from.press(forDuration: 0.8, thenDragTo: from.withOffset(CGVector(dx: e.frame.width, dy: 0)), withVelocity: 80, thenHoldForDuration: 0.2)
    XCTAssertEqual(settledText { $0 == "Aè" }, "Aè")
    // hold space, slide left past the start, then type: the letter lands first (capitalised or not, as the
    // start of the field may ask)
    let space = key("space").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    space.press(forDuration: 0.7, thenDragTo: space.withOffset(CGVector(dx: -60, dy: 0)), withVelocity: 80, thenHoldForDuration: 0.2)
    type("x")
    XCTAssertEqual(settledText { $0.lowercased() == "xaè" }.lowercased(), "xaè")
    shot("08-accent-and-trackpad")
  }

  /// Holding space and letting go opens the dictation strip, with no space typed and no red key on the keyboard.
  func testHoldingSpaceDictates() {
    app.launchEnvironment["V2T_DICTATE_WITH"] = "holdSpace"
    app.launchEnvironment["V2T_PREVIEW_RECORDING"] = "asked"
    launch()
    showKeyboard()
    XCTAssertFalse(key("mic").exists)
    type("a")
    let space = key("space").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    space.press(forDuration: 1, thenDragTo: space.withOffset(CGVector(dx: -60, dy: 0)), withVelocity: 80, thenHoldForDuration: 0.2)
    XCTAssertFalse(app.buttons["v2t.recording.done"].waitForExistence(timeout: 2), "a slide dictated")
    space.press(forDuration: 1)
    XCTAssertTrue(app.buttons["v2t.recording.done"].waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertEqual(text, "A")
    XCTAssertEqual(app.buttons["v2t.recording.done"].value as? String, "Background")
    shot("09-space-held-dictates")
  }

  func testSlidingUpOnSpaceRecordsInTheKeyboard() {
    checkUpwardHold("space", preferKeyboard: false, expected: "Keyboard")
  }

  func testSlidingUpOnMicReversesTheAdvancedDefault() {
    checkUpwardHold("mic", preferKeyboard: true, expected: "Background")
  }

  private func checkUpwardHold(_ id: String, preferKeyboard: Bool, expected: String) {
    app.launchEnvironment["V2T_DICTATE_WITH"] = "both"
    app.launchEnvironment["V2T_KEYBOARD_RECORDS_ITSELF"] = preferKeyboard ? "1" : "0"
    app.launchEnvironment["V2T_PREVIEW_RECORDING"] = "asked"
    launch()
    showKeyboard()
    let centre = key(id).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    centre.press(forDuration: 0.8, thenDragTo: centre.withOffset(CGVector(dx: 0, dy: -32)),
                 withVelocity: 100, thenHoldForDuration: 0.3)
    let done = app.buttons["v2t.recording.done"]
    XCTAssertTrue(done.waitForExistence(timeout: 5))
    XCTAssertEqual(done.value as? String, expected)
    XCTAssertFalse(app.descendants(matching: .any)["v2t.history.0"].exists)
  }

  func testSpanishLayoutRestoresAccentsAndEnye() {
    launch(layout: "es")
    showKeyboard()
    XCTAssertTrue(key("letters-ñ").exists)
    type("manana tambien ")
    XCTAssertEqual(text, "Mañana también ")
    shot("06-spanish-layout")
  }

  func testAppleKeyboardBaseline() {
    launch()
    showKeyboard()
    leaveV2TKeyboard(app)  // hands over to the next keyboard, Apple's
    // Apple's keys carry bare identifiers ("space"); v2t's are prefixed ("key.space")
    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "space").firstMatch.waitForExistence(timeout: 5), app.debugDescription)
    shot("07-apple-keyboard-baseline")
    app.buttons["Next keyboard"].firstMatch.tap()  // back to v2t for the next run
  }
}
