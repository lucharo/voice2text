import XCTest

/// Settings is a few rows, each opening one page with no page under it (Luis, 18 Dec 2026: "at maximum one level
/// deep"); Learn from typing is on the Dictionary tab.
@MainActor final class SettingsPagesUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  override func setUp() {
    continueAfterFailure = false
    app.launch()
  }

  /// The rows that push a page, each drawn with a forward chevron, counted over the whole page: the list loads its
  /// rows as they scroll in, so it is read after every swipe and the most seen at once is kept.
  private func linksOnPage() -> Int {
    let list = app.collectionViews.firstMatch
    XCTAssertTrue(list.waitForExistence(timeout: 5), app.debugDescription)
    var seen = Set<String>()
    for _ in 0..<12 {
      for chevron in list.images.matching(identifier: "chevron.forward").allElementsBoundByIndex where chevron.exists {
        // the row's own label tells two chevrons apart across swipes; its frame moves as the page scrolls
        let row = list.cells.containing(.image, identifier: "chevron.forward").allElementsBoundByIndex
          .first { $0.frame.contains(CGPoint(x: chevron.frame.midX, y: chevron.frame.midY)) }
        seen.insert(row?.buttons.firstMatch.label ?? "\(chevron.frame)")
      }
      let before = list.cells.allElementsBoundByIndex.last?.frame
      list.swipeUp(velocity: .slow)
      if list.cells.allElementsBoundByIndex.last?.frame == before { break }  // at the bottom
    }
    return seen.count
  }

  func testEveryPageIsOneLevelDeep() {
    openSettings(app)
    shot("settings-tab")
    // Dictation, Keyboard, Notes, My details, Advanced, Developer (a test build) and About, with Finish setting up
    // while it shows
    let finishSetup = app.buttons["v2t.permissions.open"].exists
    XCTAssertTrue(app.buttons["v2t.developer.open"].exists, app.debugDescription)
    XCTAssertEqual(linksOnPage(), finishSetup ? 8 : 7, app.debugDescription)

    let pages: [(id: String, title: String, shot: String)] = [
      ("v2t.dictation.open", "Dictation", "settings-dictation"),
      ("v2t.keyboard.open", "Keyboard", "settings-keyboard"),
      ("v2t.notes.open", "Notes", "settings-notes"),
      ("v2t.details.open", "My details", "settings-my-details"),
      ("v2t.advanced.open", "Advanced", "settings-advanced"),
    ]
    for page in pages {
      openSettingsPage(app, page.id, title: page.title)
      shot(page.shot)
      XCTAssertEqual(linksOnPage(), 0, "\(page.title) opens another page: \(app.debugDescription)")
    }
    if finishSetup {
      openSettingsPage(app, "v2t.permissions.open", title: "Permissions")
      XCTAssertEqual(linksOnPage(), 0, app.debugDescription)
    }
  }

  /// Developer shows in a test build, and its one push is the typing exercise, a tool rather than a setting.
  func testDeveloperShowsInATestBuildWithTheTypingExercise() {
    openDeveloper(app)
    let log = app.switches["settings.debugLog"]
    XCTAssertTrue(log.waitForExistence(timeout: 5), app.debugDescription)
    shot("settings-developer")
    XCTAssertEqual(linksOnPage(), 1, app.debugDescription)
    XCTAssertTrue(app.buttons["settings.typingExercise"].exists, app.debugDescription)
  }

  /// One Languages row sets speech, the layout and the suggestions; the Settings row shows the choice.
  func testKeyboardHasOneLanguagesRow() {
    openSettingsPage(app, "v2t.keyboard.open", title: "Keyboard")
    let languages = app.buttons["v2t.languages"].firstMatch
    XCTAssertTrue(languages.waitForExistence(timeout: 5), app.debugDescription)
    for gone in ["Layout", "Speech language", "Suggest in both languages"] {
      XCTAssertFalse(app.staticTexts[gone].exists || app.buttons[gone].exists, "\(gone) is still a row")
    }
    languages.tap()
    let spanish = app.buttons["Español"].firstMatch
    XCTAssertTrue(spanish.waitForExistence(timeout: 5), app.debugDescription)
    spanish.tap()
    openSettings(app)
    XCTAssertEqual(app.buttons["v2t.keyboard.open"].label, "Keyboard, Español")

    // Both keeps the layout picked before it: English, as a new install has it
    openSettingsPage(app, "v2t.keyboard.open", title: "Keyboard")
    languages.tap()
    app.buttons["English"].firstMatch.tap()
    languages.tap()
    app.buttons["Both"].firstMatch.tap()
    openSettings(app)
    XCTAssertEqual(app.buttons["v2t.keyboard.open"].label, "Keyboard, Both")
  }

  /// Learn from typing is at the foot of the Dictionary tab, and no longer anywhere in Settings.
  func testLearnFromTypingIsOnTheDictionaryTab() {
    openTab(app, "Dictionary")
    let learn = app.switches["v2t.personalLearning"].firstMatch
    reveal(learn, in: app)
    XCTAssertTrue(learn.exists, app.debugDescription)
    XCTAssertTrue(app.staticTexts["v2t.personalLearning.stats"].exists, app.debugDescription)
    shot("dictionary-suggestions")
  }
}
