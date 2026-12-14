import XCTest

/// #343: Advanced offers Qwen2.5 0.5B beside Apple's model for cleanup; picking it downloads it, it is used once
/// ready, and deleting it goes back to Apple's model. Needs the model's archive on this Mac, passed as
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
    openAdvanced(app)
    let local = app.buttons["v2t.cleanupModel.local"]
    reveal(local, in: app)
    XCTAssertTrue(local.waitForExistence(timeout: 5), app.debugDescription)
    let delete = app.buttons["v2t.cleanupModel.delete"]
    if delete.exists {  // left by an earlier run: start from nothing downloaded
      delete.tap()
      app.buttons["Delete"].firstMatch.tap()
      XCTAssertTrue(delete.waitForNonExistence(timeout: 10))
    }
    XCTAssertFalse(local.isSelected)
    shot("40-cleanup-model-apple")

    local.tap()
    XCTAssertTrue(local.isSelected, "picking the model checks it while it downloads")
    shot("41-cleanup-model-getting-ready")
    // download, check, unpack and the first load (on the Simulator's CPU)
    XCTAssertTrue(delete.waitForExistence(timeout: 600), app.debugDescription)
    XCTAssertFalse(app.descendants(matching: .any)["v2t.cleanupModel.failed"].exists, app.debugDescription)
    XCTAssertTrue(local.isSelected)
    reveal(delete, in: app)
    shot("42-cleanup-model-picked")

    delete.tap()
    let confirm = app.buttons["Delete"].firstMatch
    XCTAssertTrue(confirm.waitForExistence(timeout: 5))
    confirm.tap()
    XCTAssertTrue(delete.waitForNonExistence(timeout: 10))
    XCTAssertFalse(local.isSelected)
    XCTAssertTrue(app.buttons["v2t.cleanupModel.apple"].isSelected || !app.buttons["v2t.cleanupModel.apple"].isEnabled)
  }
}
