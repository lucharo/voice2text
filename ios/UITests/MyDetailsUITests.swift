import XCTest

/// My details (#382): the keyboard offers your email, phone, name and address in fields whose content type asks for
/// them, and a tap fills the field; Settings › My details keeps them, on one page.
@MainActor final class MyDetailsUITests: XCTestCase {
  let app = XCUIApplication.v2t()
  static let seed = """
    {"givenName":"Alex","familyName":"Rivera","emails":["alex.rivera@example.com","rivera@work.example"],\
    "phones":["+44 7700 900123"],"street":"12 Market Street","city":"London","postcode":"N1 7AA","country":"United Kingdom"}
    """

  func launch(field: String?, details: String = MyDetailsUITests.seed) {
    continueAfterFailure = false
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_RESET_DICTIONARY"] = "1"
    app.launchEnvironment["V2T_MY_DETAILS"] = details
    app.launchEnvironment["V2T_TRY_FIELD"] = field ?? ""
    app.launch()
    if !keyboardIsOn(app, timeout: 5) {
      app.terminate()
      allowFullAccess()
      app.launch()
    }
  }

  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)["key.\(id)"] }
  var field: XCUIElement { app.textFields["v2t.try"] }
  func detail(_ i: Int) -> XCUIElement { app.buttons["v2t.detail.\(i)"] }

  /// Holds the space bar and slides `dx` points: the cursor moves past every letter that way.
  func slideCursor(_ dx: CGFloat) {
    let space = key("space").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    space.press(forDuration: 0.7, thenDragTo: space.withOffset(CGVector(dx: dx, dy: 0)), withVelocity: 80, thenHoldForDuration: 0.2)
  }

  func settledText(_ want: String) -> String {
    let deadline = Date().addingTimeInterval(3)
    while field.value as? String != want, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    return field.value as? String ?? ""
  }

  func showKeyboard() {
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tap()
    for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 3) {
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() }
    }
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 10), app.debugDescription)
  }

  /// An email field offers both addresses as chips; typed letters narrow them, and a tap puts the whole address in
  /// their place.
  func testEmailFieldOffersYourAddresses() {
    launch(field: "email")
    showKeyboard()
    XCTAssertTrue(detail(0).waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(detail(1).exists, app.debugDescription)
    shot("details-email")
    for ch in "ri" { key("letters-\(ch)").tap() }
    XCTAssertTrue(detail(0).waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertEqual(detail(0).label, "rivera@work.example", "only the address that starts with what was typed")
    XCTAssertFalse(detail(1).exists, app.debugDescription)
    slideCursor(-60)  // to before "ri"
    XCTAssertTrue(detail(0).waitForNonExistence(timeout: 3), "text after the cursor: a tap would leave it behind")
    slideCursor(60)  // back after it
    XCTAssertTrue(detail(0).waitForExistence(timeout: 3), app.debugDescription)
    detail(0).tap()
    XCTAssertEqual(settledText("rivera@work.example"), "rivera@work.example")
    XCTAssertFalse(detail(0).waitForExistence(timeout: 1), "the field holds the address: nothing left to offer")
  }

  /// An address field gets the whole address as one entry.
  func testAddressFieldOffersTheWholeAddress() {
    launch(field: "address")
    showKeyboard()
    XCTAssertTrue(detail(0).waitForExistence(timeout: 5), app.debugDescription)
    shot("details-address")
    let chip = detail(0).frame, chevron = app.buttons["v2t.dismiss"].frame
    XCTAssertLessThanOrEqual(chip.maxX, chevron.minX, "the long chip fits the bar, its middle cut, not its end")
    XCTAssertLessThan(chip.height, 44, "on one line")
    detail(0).tap()
    let want = "12 Market Street, London N1 7AA, United Kingdom"
    XCTAssertEqual(settledText(want), want)
  }

  /// A field with no content type gets the word suggestions only, as before.
  func testPlainFieldOffersNothing() {
    launch(field: nil)
    showKeyboard()
    XCTAssertFalse(detail(0).waitForExistence(timeout: 2), app.debugDescription)
    XCTAssertTrue(app.buttons["v2t.suggestion.1"].exists, app.debugDescription)
  }

  /// Settings › My details keeps what is typed there, and the keyboard offers it at once.
  func testSettingsPageKeepsAnEmail() {
    launch(field: "email", details: "")
    openSettingsPage(app, "v2t.details.open", title: "My details")
    app.buttons["details.email.add"].tap()
    let entry = app.textFields["details.email.0"]
    XCTAssertTrue(entry.waitForExistence(timeout: 5), app.debugDescription)
    typeWithAppleKeyboard("sam@example.org", into: entry, app: app)
    shot("settings-my-details")
    openSettings(app)  // back to Settings first: with the entry still focused, a tap on the Try tab only ends editing
    backHome(app)
    showKeyboard()
    XCTAssertTrue(detail(0).waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertEqual(detail(0).label, "sam@example.org")
  }
}
