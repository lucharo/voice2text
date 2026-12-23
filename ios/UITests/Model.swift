import XCTest

extension XCTestCase {
  /// The speech row's ready line on the home screen.
  @MainActor func modelReady(_ app: XCUIApplication) -> XCUIElement {
    app.staticTexts["Speech is ready"].firstMatch
  }

  /// Whether the home screen reads the keyboard as on (it has opened with Full Access): its Set up row is gone.
  @MainActor func keyboardIsOn(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
    // the home screen's Set up row shows until the keyboard has opened with Full Access; Settings' Finish setting up row
    // also counts the microphone, so it is not the keyboard's signal
    XCTAssertTrue(app.navigationBars["v2t"].waitForExistence(timeout: timeout), app.debugDescription)
    XCTAssertTrue(app.descendants(matching: .any)["v2t.speech"].waitForExistence(timeout: 5), app.debugDescription)
    return !app.buttons["v2t.setUp"].waitForExistence(timeout: 2)
  }

  /// One entry on the Dictionary tab: a field holding the word, or either side of a replacement.
  @MainActor func dictionaryEntry(_ app: XCUIApplication, _ text: String) -> XCUIElement {
    app.textFields.matching(NSPredicate(format: "value == %@", text)).firstMatch
  }

  /// Adds a word or `heard => written` through the Dictionary tab's one add field.
  @MainActor func addToDictionary(_ entry: String, app: XCUIApplication) {
    let field = app.textFields["v2t.dict.add"]
    typeWithAppleKeyboard(entry, into: field, app: app)
    field.typeText("\n")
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

  /// The Settings tab's first page, coming back from a page under it if the tab was left there.
  @MainActor func openSettings(_ app: XCUIApplication) {
    openTab(app, "Settings")
    for _ in 0..<3 where !app.navigationBars["Settings"].waitForExistence(timeout: 1) {
      app.navigationBars.buttons.firstMatch.tap()
    }
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), app.debugDescription)
  }

  /// Opens the page under the Settings row `id`, titled `title`. The tab keeps the page it was left on.
  @MainActor func openSettingsPage(_ app: XCUIApplication, _ id: String, title: String) {
    openTab(app, "Settings")
    if app.navigationBars[title].waitForExistence(timeout: 1) { return }
    openSettings(app)
    let row = app.buttons[id]
    for _ in 0..<10 where !(row.exists && row.isHittable) { app.swipeUp(velocity: .slow) }
    row.tap()
    XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5), app.debugDescription)
  }

  /// Settings › Dictation: Keep the mic ready and cleanup.
  @MainActor func openDictation(_ app: XCUIApplication) { openSettingsPage(app, "v2t.dictation.open", title: "Dictation") }

  /// Settings › Advanced: Permissions, the microphone's timeout and choice, the models and Storage.
  @MainActor func openAdvanced(_ app: XCUIApplication) { openSettingsPage(app, "v2t.advanced.open", title: "Advanced") }

  /// Settings › Developer, in a test build: the keyboard debug log and the typing exercise.
  @MainActor func openDeveloper(_ app: XCUIApplication) { openSettingsPage(app, "v2t.developer.open", title: "Developer") }

  /// How many dictations History holds, from the count under its title (none shows when it is empty).
  @MainActor func historyCount(_ app: XCUIApplication) -> Int {
    openTab(app, "History")
    XCTAssertTrue(app.navigationBars["History"].waitForExistence(timeout: 5), app.debugDescription)
    let count = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+ dictations?'")).firstMatch
    guard count.waitForExistence(timeout: 2) else { return 0 }
    return Int(count.label.split(separator: " ")[0]) ?? -1
  }

  /// Taps Download when the model is not on the Simulator yet (the app never downloads it by itself, #124), then
  /// waits for it to be ready: about 0.5 GB once, so allow for a slow network.
  @MainActor func downloadModelIfNeeded(_ app: XCUIApplication) {
    let download = app.buttons["v2t.model.download"]
    if !modelReady(app).waitForExistence(timeout: 5), download.waitForExistence(timeout: 30) { download.tap() }
    XCTAssertTrue(modelReady(app).waitForExistence(timeout: 1200), "model never became ready")
  }
}
