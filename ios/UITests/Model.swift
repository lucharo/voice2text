import XCTest

extension XCTestCase {
  /// The speech row's ready line on the home screen.
  @MainActor func modelReady(_ app: XCUIApplication) -> XCUIElement {
    app.staticTexts["Speech is ready"].firstMatch
  }

  /// Whether the home screen reads the keyboard as on (it has opened with Full Access): its Set up row is gone.
  @MainActor func keyboardIsOn(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
    // the home screen's Set up row shows until the keyboard has opened with Full Access; the Permissions row's value
    // also counts the microphone, so it is not the keyboard's signal
    XCTAssertTrue(app.navigationBars["v2t"].waitForExistence(timeout: timeout), app.debugDescription)
    XCTAssertTrue(app.descendants(matching: .any)["v2t.speech"].waitForExistence(timeout: 5), app.debugDescription)
    return !app.buttons["v2t.setUp"].waitForExistence(timeout: 2)
  }

  /// Opens one of the home screen's tabs (#283): Try, History, Dictionary or Settings.
  @MainActor func openTab(_ app: XCUIApplication, _ name: String) {
    let tab = app.tabBars.buttons[name]
    XCTAssertTrue(tab.waitForExistence(timeout: 10), app.debugDescription)
    tab.tap()
  }

  /// Back to the Try tab, the home screen's first.
  @MainActor func backHome(_ app: XCUIApplication) {
    openTab(app, "Try")
    XCTAssertTrue(app.navigationBars["v2t"].waitForExistence(timeout: 5), app.debugDescription)
  }

  /// The Settings tab's first page, coming back from Advanced or a page under it if the tab was left there.
  @MainActor func openSettings(_ app: XCUIApplication) {
    openTab(app, "Settings")
    for _ in 0..<3 where !app.navigationBars["Settings"].waitForExistence(timeout: 1) {
      app.navigationBars.buttons.firstMatch.tap()
    }
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), app.debugDescription)
  }

  /// Opens Advanced from the Settings tab: the microphone's timeout and choice, the skin tone, the model, Storage
  /// and, in a test build, Debugging. The tab keeps the page it was left on.
  @MainActor func openAdvanced(_ app: XCUIApplication) {
    openTab(app, "Settings")
    if app.navigationBars["Advanced"].waitForExistence(timeout: 1) { return }
    let row = app.buttons["v2t.advanced.open"]
    for _ in 0..<10 where !(row.exists && row.isHittable) { app.swipeUp(velocity: .slow) }
    row.tap()
    XCTAssertTrue(app.navigationBars["Advanced"].waitForExistence(timeout: 5), app.debugDescription)
  }

  /// How many dictations History holds, from the count under its title (none shows when it is empty).
  @MainActor func historyCount(_ app: XCUIApplication) -> Int {
    openTab(app, "History")
    XCTAssertTrue(app.navigationBars["History"].waitForExistence(timeout: 5), app.debugDescription)
    let count = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+ dictations?'")).firstMatch
    guard count.waitForExistence(timeout: 2) else { return 0 }
    return Int(count.label.split(separator: " ")[0]) ?? -1
  }

  /// Taps Download when the model is not on the Simulator yet (the app never downloads it by itself, #124), then
  /// waits for it to be ready: 627 MB once, so allow for a slow network.
  @MainActor func downloadModelIfNeeded(_ app: XCUIApplication) {
    let download = app.buttons["v2t.model.download"]
    if !modelReady(app).waitForExistence(timeout: 5), download.waitForExistence(timeout: 30) { download.tap() }
    XCTAssertTrue(modelReady(app).waitForExistence(timeout: 1200), "model never became ready")
  }
}
