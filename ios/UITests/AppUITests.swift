import XCTest

/// The companion app's own screens: the dictionary editor keeps what you add across a relaunch, and the
/// cleanup switch drives the recommendation card. Needs the speech model already on the Simulator only for
/// the ready row; nothing here records audio.
@MainActor final class AppUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  func testDictionaryEditorKeepsEntriesAcrossARelaunch() {
    continueAfterFailure = false
    app.launch()
    openTab(app, "Dictionary")
    let term = "Fluide\(Int.random(in: 1000...9999))"  // unique per run, so a rerun never meets its own entry
    typeWithAppleKeyboard(term, into: app.textFields["v2t.dict.term"], app: app)
    app.buttons["v2t.dict.addTerm"].tap()
    XCTAssertTrue(app.staticTexts[term].waitForExistence(timeout: 5), app.debugDescription)
    shot("20-dictionary-editor")
    // iCloud sync is on unless turned off; how a sync went depends on the Simulator's iCloud account, so it is not
    // checked here (ICloudSyncTests cover each outcome against a fake)
    let iCloud = app.switches["v2t.dict.iCloud"]
    reveal(iCloud, in: app)
    XCTAssertEqual(iCloud.value as? String, "1", iCloud.label)

    app.terminate()
    app.launch()
    openTab(app, "Dictionary")
    XCTAssertTrue(app.staticTexts[term].waitForExistence(timeout: 5), "term lost on relaunch")

    // swipe to delete, and the deletion sticks too
    app.staticTexts[term].swipeLeft()
    app.buttons["Delete"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts[term].waitForNonExistence(timeout: 5))
    app.terminate()
    app.launch()
    openTab(app, "Dictionary")
    XCTAssertFalse(app.staticTexts[term].waitForExistence(timeout: 2), "deleted term came back")
  }

  /// The Settings tab keeps what most people change; the rarely changed settings and, in a test build, Debugging
  /// are under Advanced (#283).
  func testRarelyChangedSettingsAreUnderAdvanced() {
    continueAfterFailure = false
    app.launch()
    XCTAssertTrue(app.navigationBars["v2t"].waitForExistence(timeout: 10), app.debugDescription)
    shot("24-home-try")
    openSettings(app)
    let layout = app.buttons["Layout"].firstMatch
    reveal(layout, in: app)  // below the fold at the largest text sizes
    XCTAssertTrue(layout.exists || app.staticTexts["Layout"].exists, app.debugDescription)
    XCTAssertFalse(app.buttons["settings.skinTone"].firstMatch.exists, "the skin tone is on the home screen")
    shot("25-settings")
    openAdvanced(app)
    let microphone = app.descendants(matching: .any)["v2t.microphoneChoice"].firstMatch
    XCTAssertTrue(microphone.waitForExistence(timeout: 5), app.debugDescription)
    let skinTone = app.buttons["settings.skinTone"].firstMatch
    reveal(skinTone, in: app)  // below the fold at the largest text sizes
    XCTAssertTrue(skinTone.exists, app.debugDescription)
    let log = app.switches["settings.debugLog"].firstMatch
    for _ in 0..<20 where !(log.exists && log.isHittable) { app.swipeUp(velocity: .slow) }  // a long page at the largest text sizes
    XCTAssertTrue(log.exists, "no Debugging section under Advanced in a test build")
    XCTAssertTrue(app.buttons["settings.debugLogExport"].exists)
    let exercise = app.buttons["settings.typingExercise"]
    for _ in 0..<20 where !(exercise.exists && exercise.isHittable) { app.swipeUp(velocity: .slow) }  // a long page at the largest text sizes
    XCTAssertTrue(exercise.exists)
    shot("26-advanced")
  }

  /// The home screen's cleanup switch, and the model card under Advanced that says what cleanup this device gets.
  func testCleanupSwitchDrivesTheModelCard() {
    continueAfterFailure = false
    app.launch()
    shot("21-home-top")
    openSettings(app)
    let cleanup = app.switches["v2t.cleanup"].firstMatch
    reveal(cleanup, in: app)
    guard cleanup.isEnabled else {
      let why = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Unavailable:'")).firstMatch
      XCTAssertTrue(why.exists, app.debugDescription)
      shot("22-cleanup-unavailable")
      return
    }
    if (cleanup.value as? String) != "1" { cleanup.switches.firstMatch.tap() }
    let card = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Cleanup: Apple Intelligence, on this'")).firstMatch
    openAdvanced(app)
    reveal(card, in: app)
    XCTAssertTrue(card.exists, app.debugDescription)
    shot("22-cleanup-on")
    openSettings(app)

    flip(cleanup)
    openAdvanced(app)
    let off = app.staticTexts["Cleanup: off"]
    reveal(off, in: app)
    XCTAssertTrue(off.waitForExistence(timeout: 3))
    shot("23-cleanup-off")
    openSettings(app)
    flip(cleanup)
  }

  /// Scrolls back up to `toggle`, clear of the navigation bar, and flips it.
  func flip(_ toggle: XCUIElement) {
    revealAbove(toggle, in: app)
    toggle.switches.firstMatch.tap()
  }

  func testACachedModelNeverShowsAsDownloading() {
    let ready = modelReady(app)
    app.launch()
    downloadModelIfNeeded(app)  // a fresh Simulator has no model until Download is tapped
    app.terminate()
    app.launch()
    // sample the model row from launch until ready: it may say Preparing, never Downloading
    let deadline = Date().addingTimeInterval(300)
    var sawDownloading = false, first = true
    while !ready.exists, Date() < deadline {
      if app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Downloading'")).firstMatch.exists { sawDownloading = true }
      if first { shot("24-cached-model-loading"); first = false }
      RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    }
    XCTAssertTrue(ready.exists, "model never became ready")
    XCTAssertFalse(sawDownloading, "a cached model showed as downloading")
  }
}
