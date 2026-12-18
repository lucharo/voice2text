import XCTest

/// My details (#382): the keyboard offers your email, phone, name and address in fields whose content type asks for
/// them, and a tap fills the field; Settings › My details keeps them, on one page.
@MainActor final class MyDetailsUITests: XCTestCase {
  let app = XCUIApplication.v2t()
  static let seed = """
    {"givenName":"Alex","familyName":"Rivera","emails":["alex.rivera@example.com","alex@work.example"],\
    "phones":["+44 7700 900123"],"street":"12 Market Street","city":"London","postcode":"N1 7AA","country":"United Kingdom"}
    """

  func launch(field: String?, bar: String = "a", details: String = MyDetailsUITests.seed) {
    continueAfterFailure = false
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_RESET_DICTIONARY"] = "1"
    app.launchEnvironment["V2T_MY_DETAILS"] = details
    app.launchEnvironment["V2T_DETAILS_BAR"] = bar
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

  /// Opens the entries where the option keeps them: in the bar for A and B, behind the person button for C.
  func openDetails(_ bar: String) {
    guard bar == "c" else { return }
    let button = app.buttons["v2t.details.button"]
    XCTAssertTrue(button.waitForExistence(timeout: 5), app.debugDescription)
    button.tap()
  }

  /// An email field offers both addresses; typed letters narrow them, and a tap puts the whole address in their place.
  func fillsEmail(bar: String) {
    launch(field: "email", bar: bar)
    showKeyboard()
    openDetails(bar)
    XCTAssertTrue(detail(0).waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(detail(1).exists, app.debugDescription)
    shot("details-\(bar)-email")
    if bar == "c" { app.buttons["v2t.details.close"].tap() }
    for ch in "alex" { key("letters-\(ch)").tap() }
    openDetails(bar)
    XCTAssertTrue(detail(1).waitForExistence(timeout: 5), app.debugDescription)
    detail(1).tap()
    XCTAssertEqual(settledText("alex@work.example"), "alex@work.example")
    XCTAssertFalse(detail(0).waitForExistence(timeout: 1), "the field holds the address: nothing left to offer")
  }

  func testOptionAInTheWordSlots() { fillsEmail(bar: "a") }
  func testOptionBAsChips() { fillsEmail(bar: "b") }
  func testOptionCBehindAButton() { fillsEmail(bar: "c") }

  /// An address field gets the whole address as one entry.
  func testAddressFieldOffersTheWholeAddress() {
    for bar in ["a", "b", "c"] {
      launch(field: "address", bar: bar)
      showKeyboard()
      openDetails(bar)
      XCTAssertTrue(detail(0).waitForExistence(timeout: 5), app.debugDescription)
      shot("details-\(bar)-address")
      detail(0).tap()
      let want = "12 Market Street, London N1 7AA, United Kingdom"
      XCTAssertEqual(settledText(want), want)
      app.terminate()
    }
  }

  /// A field with no content type gets the word suggestions only, as before.
  func testPlainFieldOffersNothing() {
    launch(field: nil, bar: "c")
    showKeyboard()
    XCTAssertFalse(detail(0).waitForExistence(timeout: 2), app.debugDescription)
    XCTAssertFalse(app.buttons["v2t.details.button"].exists, app.debugDescription)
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
