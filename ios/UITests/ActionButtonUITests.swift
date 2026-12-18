import XCTest

/// How to put Record a Voice Note on the Action button (#365): from an empty Notes tab until the shortcut has run, and
/// on Settings › Notes always. Skipped on a device without the button.
@MainActor final class ActionButtonUITests: XCTestCase {
  let app = XCUIApplication.v2t()
  private var hint: XCUIElement { app.descendants(matching: .any)["v2t.notes.actionButton"].firstMatch }

  /// From the Simulator's own model (iPhone16,x on), not from the rows under test, so a row that goes missing fails.
  private func skipWithoutTheButton() throws {
    let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
    let family = model.hasPrefix("iPhone") ? Int(model.dropFirst("iPhone".count).prefix { $0 != "," }) ?? 0 : 0
    try XCTSkipUnless(family >= 16, "no Action button on \(model)")
  }

  private func openNotes(shortcutRan: Bool) throws {
    try skipWithoutTheButton()
    continueAfterFailure = false
    app.launchEnvironment["V2T_NOTE_SHORTCUT_RAN"] = shortcutRan ? "1" : "0"
    app.launchEnvironment["V2T_NOTES"] = "[]"
    app.launch()
    app.tabBars.buttons["Notes"].tap()
    XCTAssertTrue(app.staticTexts["No notes yet"].waitForExistence(timeout: 5))
  }

  func testAnEmptyNotesTabShowsTheStepsUntilTheShortcutHasRun() throws {
    try openNotes(shortcutRan: false)
    XCTAssertTrue(hint.waitForExistence(timeout: 3))
    shot("action-button-notes-hint")
    hint.tap()
    XCTAssertTrue(app.buttons["v2t.actionButton.settings"].waitForExistence(timeout: 5))
    shot("action-button-steps")

    try openNotes(shortcutRan: true)
    XCTAssertFalse(hint.exists)
  }

  func testSettingsKeepsTheStepsAndOpenSettingsLeavesV2T() throws {
    try openNotes(shortcutRan: true)
    openSettingsPage(app, "v2t.notes.open", title: "Notes")
    let open = app.buttons["v2t.actionButton.settings"]
    reveal(open, in: app)
    XCTAssertTrue(open.exists)
    XCTAssertTrue(app.staticTexts["v2t.actionButton.lastRan"].exists, app.debugDescription)
    shot("action-button-settings-row")
    open.tap()
    let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10))
    sleep(2)
    shot("action-button-ios-settings")
  }
}
