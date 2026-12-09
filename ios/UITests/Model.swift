import XCTest

extension XCTestCase {
  /// The speech row's ready line on the home screen.
  @MainActor func modelReady(_ app: XCUIApplication) -> XCUIElement {
    app.staticTexts["Speech is ready"].firstMatch
  }

  /// Whether the home screen reads the keyboard as on (it has opened with Full Access): the Permissions row says
  /// "All on", and the keyboard step is gone.
  @MainActor func keyboardIsOn(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
    // the row sits below the fold, and the list builds rows only as they scroll in
    XCTAssertTrue(app.navigationBars["v2t"].waitForExistence(timeout: timeout), app.debugDescription)
    let row = app.buttons["v2t.permissions.open"]
    for _ in 0..<10 where !row.exists { app.swipeUp(velocity: .slow) }
    let on = NSPredicate(format: "value == 'All on'")
    let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: on, object: row)], timeout: 2) == .completed
    for _ in 0..<10 where !app.textFields["v2t.try"].isHittable { app.swipeDown(velocity: .fast) }  // back to the top
    return result
  }

  /// Opens Advanced from the home screen: the microphone's timeout and choice, the skin tone, the model, Storage and,
  /// in a test build, Debugging.
  @MainActor func backHome(_ app: XCUIApplication) {
    for _ in 0..<3 where !app.navigationBars["v2t"].exists { app.navigationBars.buttons.firstMatch.tap(); sleep(1) }
    XCTAssertTrue(app.navigationBars["v2t"].waitForExistence(timeout: 5), app.debugDescription)
  }

  @MainActor func openAdvanced(_ app: XCUIApplication) {
    let row = app.buttons["v2t.advanced.open"]
    for _ in 0..<10 where !(row.exists && row.isHittable) { app.swipeUp(velocity: .slow) }
    row.tap()
    XCTAssertTrue(app.navigationBars["Advanced"].waitForExistence(timeout: 5), app.debugDescription)
  }

  /// Taps Download when the model is not on the Simulator yet (the app never downloads it by itself, #124), then
  /// waits for it to be ready: 627 MB once, so allow for a slow network.
  @MainActor func downloadModelIfNeeded(_ app: XCUIApplication) {
    let download = app.buttons["v2t.model.download"]
    if !modelReady(app).waitForExistence(timeout: 5), download.waitForExistence(timeout: 30) { download.tap() }
    XCTAssertTrue(modelReady(app).waitForExistence(timeout: 1200), "model never became ready")
  }
}
