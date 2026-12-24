import XCTest

/// #343: Tidy punctuation offers Qwen2.5 0.5B beside Apple's model; picking it downloads it, it is used once ready,
/// and deleting it in Storage goes back to Apple's model. Needs the model's archive on this Mac, passed as
/// TEST_RUNNER_V2T_LOCAL_CLEANUP_ARCHIVE=<path to qwen25-0.5b-cleanup-ctx768.aar> (from
/// tools/local_cleanup/make_archive.sh); the app downloads it from that file instead of the release.
@MainActor final class LocalCleanupUITests: XCTestCase {
  func testTheCleanupModelDownloadsWhenPickedAndCanBeDeleted() throws {
    guard let archive = ProcessInfo.processInfo.environment["V2T_LOCAL_CLEANUP_ARCHIVE"] else {
      throw XCTSkip("set TEST_RUNNER_V2T_LOCAL_CLEANUP_ARCHIVE to the model's archive")
    }
    continueAfterFailure = false
    let app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_LOCAL_CLEANUP_URL"] = URL(fileURLWithPath: archive).absoluteString
    // the default text size whatever the shared Simulator was left at: at accessibility sizes Advanced runs to nine
    // screens and the section is past reveal()'s swipes (HistoryUITests sets its size the same way)
    app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
    app.launch()
    let tidy = app.buttons["v2t.cleanup"].firstMatch, delete = app.buttons["v2t.storage.deleteCleanup"]
    /// Deletes the model in Advanced › Storage, then goes back to Settings.
    func deleteModel() {
      delete.tap()
      let confirm = app.buttons["Delete"].firstMatch
      XCTAssertTrue(confirm.waitForExistence(timeout: 5))
      confirm.tap()
      XCTAssertTrue(delete.waitForNonExistence(timeout: 10))
    }
    openAdvanced(app)
    reveal(app.buttons["v2t.storage.clearHistory"], in: app)
    if delete.exists { deleteModel() }  // left by an earlier run: start from nothing downloaded
    openSettings(app)
    XCTAssertFalse(tidy.label.contains("Faster cleanup"), tidy.label)

    tidy.tap()
    let faster = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Faster cleanup'")).firstMatch
    XCTAssertTrue(faster.waitForExistence(timeout: 5), app.debugDescription)
    faster.tap()
    // download, check, unpack and the first load (on the Simulator's CPU), each on a line under the row
    let preparing = app.staticTexts["v2t.cleanupModel.preparing"]
    XCTAssertTrue(preparing.waitForExistence(timeout: 600), app.debugDescription)
    XCTAssertTrue(tidy.label.contains("Faster cleanup"), "the row says so while it gets ready: \(tidy.label)")
    shot("41-tidy-faster-getting-ready")
    XCTAssertTrue(preparing.waitForNonExistence(timeout: 600), app.debugDescription)
    XCTAssertFalse(app.descendants(matching: .any)["v2t.cleanupModel.failed"].exists, app.debugDescription)
    XCTAssertTrue(tidy.label.contains("Faster cleanup"), tidy.label)
    shot("42-tidy-faster")

    openAdvanced(app)
    reveal(delete, in: app)
    shot("43-storage-with-faster-cleanup")
    deleteModel()
    openSettings(app)
    XCTAssertFalse(tidy.label.contains("Faster cleanup"), tidy.label)
  }
}
