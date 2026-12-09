import XCTest

/// PROTOTYPE (#283): screenshots of the three home layouts for Luis to pick from. Throwaway, with SettingsVariants.swift.
@MainActor final class VariantShotsUITests: XCTestCase {
  func launch(_ v: String) -> XCUIApplication {
    let app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_SETTINGS_VARIANT"] = v
    app.launchEnvironment["V2T_PREVIEW_UPGRADE"] = "1"
    app.launchEnvironment["V2T_PREVIEW_KEYBOARD_ON"] = "1"
    app.launchEnvironment["V2T_HISTORY"] = HistoryUITests.seed
    app.launch()
    XCTAssertTrue(app.descendants(matching: .any)["v2t.variant.\(v)"].waitForExistence(timeout: 20), app.debugDescription)
    sleep(2)
    return app
  }

  func open(_ label: String, in app: XCUIApplication) {
    let b = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
    reveal(b, in: app)
    b.tap()
    sleep(2)
  }

  func testA() {
    let app = launch("A")
    shot("A-1-home")
    app.swipeUp(velocity: .slow); sleep(1)
    shot("A-2-home-end")
    open("Advanced", in: app)
    shot("A-3-advanced")
  }

  func testB() {
    let app = launch("B")
    shot("B-1-try")
    app.buttons["Settings"].firstMatch.tap(); sleep(2)
    shot("B-2-settings")
    open("Advanced", in: app)
    shot("B-3-advanced")
  }

  func testC() {
    let app = launch("C")
    shot("C-1-home")
    open("Dictation", in: app)
    shot("C-2-dictation")
    app.navigationBars.buttons.firstMatch.tap(); sleep(1)
    open("Advanced", in: app)
    shot("C-3-advanced")
  }
}
