import XCTest

/// Real first launches and cold reads of the preference. No microphone or speech download required.
@MainActor final class KeyboardGuideUITests: XCTestCase {
  private let app = XCUIApplication()

  private func launch(first: Bool, large: Bool = false) throws {
    continueAfterFailure = false
    try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPad has fixed keys")
    app.launchEnvironment = ["V2T_LAYOUT": "en", "V2T_FIRST_LAUNCH": first ? "1" : "0"]
    app.launchArguments = large ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
    app.launch()
  }

  private func tour(large: Bool = false, capture: Bool = false) throws {
    try launch(first: true, large: large)
    let welcome = app.buttons["v2t.onboarding.next"]
    XCTAssertTrue(welcome.waitForExistence(timeout: 15))
    welcome.tap()
    let title = app.staticTexts["guide.title"], next = app.buttons["guide.next"]
    XCTAssertTrue(title.waitForExistence(timeout: 5))
    XCTAssertEqual(title.label, "Swipe to type")
    if capture { shot(large ? "large-swipe" : "guide-swipe") }
    next.tap()
    XCTAssertEqual(title.label, "Find your words")
    if capture { shot(large ? "large-words" : "guide-words") }
    next.tap()
    XCTAssertEqual(title.label, "How will you dictate?")
    if capture { shot(large ? "large-dictate" : "guide-dictate") }
  }

  private func preview(_ name: String) {
    let photo = app.descendants(matching: .any)["guide.preview." + name].firstMatch
    XCTAssertTrue(photo.waitForExistence(timeout: 5), "Expected \(name) after selecting or reloading")
    XCTAssertTrue(photo.label.contains("If you see Apple’s mic below the keys, you can ignore it!"), photo.label)
  }

  private func choose(_ key: String, _ name: String) {
    let target = app.buttons[key].firstMatch
    reveal(target, in: app)
    target.tap()
    preview(name)
  }

  private func finish(skip: Bool = false) {
    app.buttons[skip ? "guide.skip" : "guide.next"].tap()
    let title = app.staticTexts["v2t.onboarding.title"]
    XCTAssertTrue(title.waitForExistence(timeout: 5))
    XCTAssertTrue(["Add the keyboard", "Check Full Access"].contains(title.label), title.label)
    XCTAssertEqual(app.buttons["v2t.onboarding.next"].label, "Open Settings")
  }

  func testKeyChoiceSurvivesRelaunch() throws {
    try tour()
    choose("Hold space", "space")
    finish()
    app.terminate()
    try tour(capture: true)
    preview("space")
    app.buttons["Back"].firstMatch.tap()
    XCTAssertEqual(app.staticTexts["guide.title"].label, "Find your words")
    app.buttons["guide.next"].tap()
    choose("Mic left", "left")
    shot("guide-left")
    finish()
    shot("guide-add")
    app.terminate()
    try tour()
    preview("left")
    choose("Mic right", "right")
    shot("guide-right")
    finish()
    app.terminate()
    try tour()
    preview("right")
    choose("Hold space", "space")
    finish()
    app.terminate()
    try tour()
    preview("space")
  }

  func testLargestTextKeepsChoicesReachable() throws {
    try tour(large: true, capture: true)
    XCTAssertFalse(app.segmentedControls["guide.choices"].exists)
    choose("Mic right", "right")
    shot("large-choice")
    finish(skip: true)
    let instruction = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Allow Full Access")).firstMatch
    XCTAssertTrue(instruction.waitForExistence(timeout: 5))
    reveal(instruction, in: app)
    XCTAssertTrue(instruction.isHittable)
    let open = app.buttons["v2t.onboarding.next"]
    XCTAssertLessThanOrEqual(instruction.frame.maxY, open.frame.minY)
    shot("large-access")
    reveal(open, in: app)
    XCTAssertTrue(open.isHittable)
    shot("large-open")
  }

  func testSkipAndUnchangedContinueKeepBothAndTheSide() throws {
    try launch(first: false)
    openSettingsPage(app, "v2t.keyboard.open", title: "Keyboard")
    let mode = app.buttons["settings.dictateWith"].firstMatch
    reveal(mode, in: app)
    mode.tap()
    app.buttons["Space or mic key"].firstMatch.tap()
    let side = app.buttons["settings.micKeySide"].firstMatch
    reveal(side, in: app)
    side.tap()
    app.buttons["Right of space"].firstMatch.tap()
    app.terminate()
    try tour()
    preview("bothRight")
    choose("Mic left", "left")
    finish(skip: true)
    app.terminate()
    try tour()
    preview("bothRight")
    finish()
    app.terminate()
    try tour()
    preview("bothRight")
    choose("Hold space", "space")
    finish()
  }

  func testTryResumesWithoutTheTour() throws {
    try launch(first: true)  // clear the previous Full Access observation, even on a reused Simulator
    XCTAssertTrue(app.buttons["v2t.onboarding.next"].waitForExistence(timeout: 15))
    app.terminate()
    try launch(first: false)
    let resume = app.buttons["v2t.setUp"]
    XCTAssertTrue(resume.waitForExistence(timeout: 10))
    shot("guide-try")
    resume.tap()
    let title = app.staticTexts["v2t.onboarding.title"]
    XCTAssertTrue(title.waitForExistence(timeout: 5))
    XCTAssertFalse(app.staticTexts["guide.title"].exists)
    XCTAssertTrue(["Add the keyboard", "Check Full Access"].contains(title.label), title.label)
    let why = app.descendants(matching: .any)["Why Full Access?"].firstMatch
    XCTAssertTrue(why.waitForExistence(timeout: 5))
    why.tap()
    XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "iCloud")).firstMatch.waitForExistence(timeout: 5))
    shot("guide-privacy")
  }
}
