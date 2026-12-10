import XCTest

/// First launch and About v2t: onboarding opens by itself once after install; About's row on the home screen opens
/// the About page any time.
@MainActor final class AboutUITests: XCTestCase {
  let app = XCUIApplication()
  var headline: XCUIElement { app.staticTexts["v2t.about.headline"] }

  /// Onboarding (#283) opens by itself on the first launch: what v2t is, then the keyboard step; Skip leads to the
  /// home screen, and it never opens by itself again.
  func testOnboardingOpensOnTheFirstLaunchOnly() {
    continueAfterFailure = false
    app.launchEnvironment["V2T_FIRST_LAUNCH"] = "1"  // as just installed
    app.launch()
    let title = app.staticTexts["v2t.onboarding.title"]
    XCTAssertTrue(title.waitForExistence(timeout: 10), app.debugDescription)
    shot("05-onboarding-welcome")
    app.buttons["v2t.onboarding.next"].tap()
    XCTAssertTrue(app.staticTexts["Add the keyboard"].waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(app.buttons["Open Settings"].exists, app.debugDescription)
    shot("06-onboarding-keyboard")

    app.buttons["v2t.onboarding.skip"].tap()

    XCTAssertTrue(title.waitForNonExistence(timeout: 5))
    XCTAssertTrue(app.textFields["v2t.try"].waitForExistence(timeout: 5), "Skip did not lead to the home screen")
    // the keyboard step left undone stays on the home screen, as a row that opens onboarding again
    XCTAssertTrue(app.buttons["v2t.setUp"].exists, app.debugDescription)
    app.terminate()
    app.launchEnvironment.removeValue(forKey: "V2T_FIRST_LAUNCH")  // the second launch keeps what the first stored
    app.launch()
    XCTAssertTrue(app.textFields["v2t.try"].waitForExistence(timeout: 10))
    XCTAssertFalse(title.waitForExistence(timeout: 3), "onboarding opened again on the second launch")
  }

  func testReopensFromItsRow() {
    continueAfterFailure = false
    app.launchEnvironment["V2T_FIRST_LAUNCH"] = "0"
    app.launch()
    openTab(app, "Settings")
    let row = app.buttons["v2t.about.open"]
    reveal(row, in: app)

    row.tap()

    XCTAssertTrue(headline.waitForExistence(timeout: 5), app.debugDescription)
    shot("07-about-from-row")
  }

  /// The line under the About v2t row: which version, which build, and what kind of build the app takes itself for.
  func testTheHomePageEndsWithTheVersionAndTheKindOfBuild() {
    continueAfterFailure = false
    app.launchEnvironment["V2T_FIRST_LAUNCH"] = "0"
    app.launch()
    openTab(app, "Settings")
    let line = app.staticTexts["v2t.version"]
    reveal(line, in: app)

    let label = line.label

    XCTAssertTrue(label.hasPrefix("v2t "), label)
    // UI tests run a debug build in the Simulator; either name is this build told apart from the App Store's
    XCTAssertTrue(label.hasSuffix(", debug build") || label.hasSuffix(", Simulator"), label)
    shot("08-home-version-line")
    openAdvanced(app)
    let log = app.switches["settings.debugLog"]
    reveal(log, in: app)
    XCTAssertTrue(log.exists, "such a build shows Debugging: \(app.debugDescription)")
  }
}
