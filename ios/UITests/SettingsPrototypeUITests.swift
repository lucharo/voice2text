import XCTest

/// PROTOTYPE, wipe me: screenshots of the three simpler Settings tabs.
@MainActor final class SettingsPrototypeUITests: XCTestCase {
  func launch(_ variant: String) -> XCUIApplication {
    continueAfterFailure = false
    let app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_SETTINGS_PROTO"] = variant
    app.launch()
    XCTAssertTrue(app.navigationBars["v2t"].waitForExistence(timeout: 10), app.debugDescription)
    openSettings(app)
    return app
  }

  func testA() {
    let app = launch("A")
    shot("settings-A")
    app.buttons["v2t.more.open"].tap()
    XCTAssertTrue(app.navigationBars["More"].waitForExistence(timeout: 5))
    shot("settings-A-more")
  }

  func testB() {
    let app = launch("B")
    shot("settings-B")
    app.buttons["v2t.dictation.open"].tap()
    XCTAssertTrue(app.navigationBars["Dictation"].waitForExistence(timeout: 5))
    shot("settings-B-dictation")
  }

  func testC() {
    let app = launch("C")
    shot("settings-C")
    openTab(app, "Notes")
    let gear = app.buttons["v2t.notes.settings"]
    XCTAssertTrue(gear.waitForExistence(timeout: 5), app.debugDescription)
    shot("settings-C-notes")
    gear.tap()
    XCTAssertTrue(app.navigationBars["Notes settings"].waitForExistence(timeout: 5))
    shot("settings-C-notes-sheet")
  }
}
