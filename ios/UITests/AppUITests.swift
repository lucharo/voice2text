import XCTest

/// The companion app's own screens: the dictionary editor keeps what you add across a relaunch, and the
/// cleanup switch drives the recommendation card. Needs the speech model already on the Simulator only for
/// the ready row; nothing here records audio.
@MainActor final class AppUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  private func openReadOnlyDictionary() throws -> URL {
    continueAfterFailure = false
    let dir = try testFiles(for: app)
    try Data("Maple".utf8).write(to: dir.appending(path: "dictionary.txt"))
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    app.launch()
    openTab(app, "Dictionary")
    XCTAssertTrue(dictionaryEntry(app, "Maple").waitForExistence(timeout: 5))
    return dir
  }

  private func makeWritable(_ dir: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
  }

  private func openFileEditor() {
    app.buttons["v2t.dict.menu"].tap()
    app.buttons["Edit as text"].tap()
    XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 5))
  }

  func testDictionaryFileSurvivesAFailedSave() throws {
    let dir = try openReadOnlyDictionary()
    openFileEditor()
    let editor = app.textViews.firstMatch
    typeWithAppleKeyboard("Cedar", into: editor, app: app)
    let draft = try XCTUnwrap(editor.value as? String)
    XCTAssertTrue(draft.contains("Cedar"))
    app.navigationBars.buttons.firstMatch.tap()

    let warned = app.alerts.firstMatch.waitForExistence(timeout: 5)
    shot("dictionary-file")
    if warned { app.alerts.buttons["OK"].tap() }
    openFileEditor()
    XCTAssertEqual(editor.value as? String, draft)
    XCTAssertTrue(warned)
    try makeWritable(dir)
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertTrue(dictionaryEntry(app, draft).waitForExistence(timeout: 5))
    XCTAssertEqual(try String(contentsOf: dir.appending(path: "dictionary.txt"), encoding: .utf8), draft)
  }

  private func failRowEdit() throws -> (URL, XCUIElement) {
    let dir = try openReadOnlyDictionary()
    let entry = dictionaryEntry(app, "Maple")
    entry.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
    entry.typeText("s\n")
    XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
    shot("dictionary-row")
    app.alerts.buttons["OK"].tap()
    let edited = dictionaryEntry(app, "Maples")
    XCTAssertTrue(edited.waitForExistence(timeout: 5))
    return (dir, edited)
  }

  func testDictionaryRowSurvivesAFailedSave() throws {
    let (dir, edited) = try failRowEdit()
    let section = app.buttons["v2t.dict.section.terms"]
    section.tap()
    XCTAssertTrue(edited.waitForNonExistence(timeout: 5))
    section.tap()
    XCTAssertTrue(edited.waitForExistence(timeout: 5))
    try makeWritable(dir)
    edited.tap()
    edited.typeText("\n")
    XCTAssertEqual(try String(contentsOf: dir.appending(path: "dictionary.txt"), encoding: .utf8), "Maples")
  }

  func testDictionaryRetryAfterAnotherWriterChangedTheRow() throws {
    let (dir, edited) = try failRowEdit()
    try makeWritable(dir)
    let file = dir.appending(path: "dictionary.txt")
    try Data("Oak".utf8).write(to: file, options: .atomic)

    edited.tap()
    edited.typeText("\n")

    XCTAssertTrue(app.alerts.buttons["Copy"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.alerts.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Maples'")).firstMatch.exists)
    app.alerts.buttons["Copy"].tap()
    XCTAssertTrue(dictionaryEntry(app, "Oak").waitForExistence(timeout: 5))
    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Oak")
  }

  func testDictionaryEditorKeepsEntriesAcrossARelaunch() {
    continueAfterFailure = false
    app.launch()
    openTab(app, "Dictionary")
    let term = "Fluide\(Int.random(in: 1000...9999))"  // unique per run, so a rerun never meets its own entry
    addToDictionary(term, app: app)
    var entry = dictionaryEntry(app, term)
    XCTAssertTrue(entry.waitForExistence(timeout: 5), app.debugDescription)
    shot("20-dictionary-editor")
    // iCloud sync is on unless turned off, so there is no Turn on button; how a sync went depends on the Simulator's
    // iCloud account, so it is not checked here (ICloudSyncTests cover each outcome against a fake)
    XCTAssertTrue(app.staticTexts["v2t.dict.iCloudStatus"].exists, app.debugDescription)
    XCTAssertFalse(app.buttons["v2t.dict.iCloudOn"].exists, "iCloud sync is off")

    // edit in place: tap past the end of the word and type; folding the section mid-edit, without Return, keeps it
    entry.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
    entry.typeText("x")
    let section = app.buttons["v2t.dict.section.terms"]
    section.tap()
    entry = dictionaryEntry(app, term + "x")
    XCTAssertTrue(entry.waitForNonExistence(timeout: 5), "folded section still shows its rows")
    XCTAssertTrue(dictionaryEntry(app, term).waitForNonExistence(timeout: 2), "folded section still shows its rows")
    app.terminate()
    app.launch()
    openTab(app, "Dictionary")
    XCTAssertEqual(section.value as? String, "Collapsed")
    section.tap()
    XCTAssertTrue(entry.waitForExistence(timeout: 5), "edit lost on relaunch")

    // swipe to delete, and the deletion sticks too
    entry.swipeLeft()
    app.buttons["Delete"].firstMatch.tap()
    XCTAssertTrue(entry.waitForNonExistence(timeout: 5))
    app.terminate()
    app.launch()
    openTab(app, "Dictionary")
    XCTAssertFalse(entry.waitForExistence(timeout: 2), "deleted term came back")
  }

  /// Advanced holds the rarely changed settings on one page; the skin tone is on Keyboard and, in a test build, the
  /// debug log and typing exercise are on Developer (#283).
  func testRarelyChangedSettingsAreUnderAdvanced() {
    continueAfterFailure = false
    app.launch()
    XCTAssertTrue(app.navigationBars["v2t"].waitForExistence(timeout: 10), app.debugDescription)
    shot("24-home-try")
    openSettings(app)
    shot("25-settings")
    openAdvanced(app)
    let microphone = app.descendants(matching: .any)["v2t.microphoneChoice"].firstMatch
    XCTAssertTrue(microphone.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(app.buttons["v2t.permissions.settings"].exists, app.debugDescription)
    XCTAssertFalse(app.switches["settings.debugLog"].firstMatch.exists, "the debug log is on Developer")
    shot("26-advanced")
    openSettingsPage(app, "v2t.keyboard.open", title: "Keyboard")
    let skinTone = app.buttons["settings.skinTone"].firstMatch
    reveal(skinTone, in: app)  // below the fold at the largest text sizes
    XCTAssertTrue(skinTone.exists, app.debugDescription)
    openDeveloper(app)
    let log = app.switches["settings.debugLog"].firstMatch
    reveal(log, in: app)
    XCTAssertTrue(log.exists, "no debug log under Developer in a test build")
    XCTAssertTrue(app.buttons["settings.debugLogExport"].exists)
    let exercise = app.buttons["settings.typingExercise"]
    for _ in 0..<20 where !(exercise.exists && exercise.isHittable) { app.swipeUp(velocity: .slow) }  // a long page at the largest text sizes
    XCTAssertTrue(exercise.exists)
  }

  /// Tidy punctuation is one menu on the first Settings page: Off, Apple Intelligence or Faster cleanup, and Advanced
  /// has no cleanup model. Off is kept over a relaunch.
  func testTidyPunctuationIsPickedFromOneMenu() {
    continueAfterFailure = false
    app.launch()
    shot("21-home-top")
    openSettings(app)
    let tidy = app.buttons["v2t.cleanup"].firstMatch
    /// A choice in the open menu: its name, then what it costs. The row itself starts with Tidy punctuation.
    func choice(_ name: String) -> XCUIElement {
      app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
    }
    func pick(_ name: String) {
      reveal(tidy, in: app)
      tidy.tap()
      XCTAssertTrue(choice(name).waitForExistence(timeout: 5), app.debugDescription)
      choice(name).tap()
      let shown = NSPredicate(format: "label CONTAINS %@", name)
      XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: shown, evaluatedWith: tidy)], timeout: 5), .completed, tidy.label)
    }

    reveal(tidy, in: app)
    tidy.tap()
    let apple = choice("Apple Intelligence")
    XCTAssertTrue(apple.waitForExistence(timeout: 5) && choice("Off").exists && choice("Faster cleanup").exists, app.debugDescription)
    let canRunApple = apple.isEnabled
    shot("22-tidy-menu")
    choice("Off").tap()
    pick("Off")
    shot("23-tidy-off")
    app.terminate()
    app.launch()
    openSettings(app)
    XCTAssertTrue(tidy.label.contains("Off"), tidy.label)

    if canRunApple { pick("Apple Intelligence") }  // as a new install, for the tests after this one
    openAdvanced(app)
    XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Cleanup model'")).count, 0, app.debugDescription)
  }

  /// On-device personal learning switch and Reset control, at the foot of the Dictionary tab (#191).
  func testPersonalLearningSwitchAndResetInTheDictionary() {
    continueAfterFailure = false
    app.launchEnvironment["V2T_SEED_PERSONAL"] = "1"
    app.launch()
    openTab(app, "Dictionary")

    let toggle = app.switches["v2t.personalLearning"].firstMatch
    reveal(toggle, in: app)
    XCTAssertTrue(toggle.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertEqual(toggle.value as? String, "1", "Learn from typing should default to on")

    let reset = app.buttons["v2t.personalLearning.reset"].firstMatch
    reveal(reset, in: app)
    XCTAssertTrue(reset.exists && reset.isEnabled, app.debugDescription)
    let stats = app.staticTexts["v2t.personalLearning.stats"].firstMatch
    XCTAssertTrue(stats.exists && stats.label.contains("3 words"), stats.label)
    shot("27-personal-learning-settings")

    // Toggling off persists across relaunch, then flip back on.
    flip(toggle)
    XCTAssertEqual(toggle.value as? String, "0")
    app.terminate()
    app.launchEnvironment.removeValue(forKey: "V2T_SEED_PERSONAL")
    app.launch()
    openTab(app, "Dictionary")
    let toggleAfter = app.switches["v2t.personalLearning"].firstMatch
    reveal(toggleAfter, in: app)
    XCTAssertEqual(toggleAfter.value as? String, "0", "switch did not persist off across relaunch")
    flip(toggleAfter)
    XCTAssertEqual(toggleAfter.value as? String, "1")

    // Reset clears learned counts after confirmation and disables the button.
    let resetAfter = app.buttons["v2t.personalLearning.reset"].firstMatch
    reveal(resetAfter, in: app)
    resetAfter.tap()
    let confirm = app.buttons["Reset"].firstMatch
    XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
    confirm.tap()
    let cleared = app.staticTexts["v2t.personalLearning.stats"].firstMatch
    XCTAssertTrue(cleared.waitForExistence(timeout: 5))
    let deadline = Date().addingTimeInterval(5)
    while !cleared.label.contains("Nothing learned yet"), Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    XCTAssertTrue(cleared.label.contains("Nothing learned yet"), cleared.label)
    XCTAssertFalse(resetAfter.isEnabled)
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
