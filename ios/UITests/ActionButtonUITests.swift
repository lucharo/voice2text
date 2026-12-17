import XCTest

/// How to put Record a Voice Note on the Action button (#365): from an empty Notes tab until the shortcut has run, and
/// from Settings always. Skipped on a device without the button.
@MainActor final class ActionButtonUITests: XCTestCase {
  let app = XCUIApplication.v2t()
  private var hint: XCUIElement { app.descendants(matching: .any)["v2t.notes.actionButton"].firstMatch }

  private func openNotes(shortcutRan: Bool) throws {
    continueAfterFailure = false
    app.launchEnvironment["V2T_NOTE_SHORTCUT_RAN"] = shortcutRan ? "1" : "0"
    app.launch()
    app.tabBars.buttons["Notes"].tap()
    try XCTSkipUnless(app.staticTexts["No notes yet"].waitForExistence(timeout: 5), "this Simulator already has notes")
  }

  func testAnEmptyNotesTabShowsTheStepsUntilTheShortcutHasRun() throws {
    try openNotes(shortcutRan: false)
    try XCTSkipUnless(hint.waitForExistence(timeout: 3), "no Action button on this device")
    shot("action-button-notes-hint")
    hint.tap()
    XCTAssertTrue(app.buttons["v2t.actionButton.settings"].waitForExistence(timeout: 5))
    shot("action-button-steps")

    try openNotes(shortcutRan: true)
    XCTAssertFalse(hint.exists)
  }

  func testSettingsKeepsTheStepsAndOpenSettingsLeavesV2T() throws {
    try openNotes(shortcutRan: true)
    app.tabBars.buttons["Settings"].tap()
    let row = app.descendants(matching: .any)["v2t.actionButton.open"].firstMatch
    reveal(row, in: app)
    try XCTSkipUnless(row.exists, "no Action button on this device")
    shot("action-button-settings-row")
    row.tap()
    app.buttons["v2t.actionButton.settings"].tap()
    let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10))
    sleep(2)
    shot("action-button-ios-settings")
  }
}
