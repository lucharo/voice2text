import XCTest

/// Settings is a few rows, each opening one page with no page under it (Luis, 18 Dec 2026: "at maximum one level
/// deep"); Learn from typing is on the Dictionary tab.
@MainActor final class SettingsPagesUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  override func setUp() {
    continueAfterFailure = false
    app.launchEnvironment["V2T_LAYOUT"] = "en"  // a new install's languages, whatever an earlier run left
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

  /// Advanced lists the speech models this device can pick: Cohere Nano beside Nemotron, or only the card on Parakeet.
  func testAdvancedOffersCohereNanoBesideNemotron() throws {
    openAdvanced(app)
    let own = app.buttons["v2t.speechModel.nemotron"], nano = app.buttons["v2t.speechModel.cohereNano"]
    reveal(nano, in: app)
    let parakeet = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'FluidAudio reports'")).firstMatch
    try XCTSkipIf(parakeet.exists, "this Simulator can't run Apple Intelligence, so it has one model")
    XCTAssertTrue(nano.exists && own.exists, app.debugDescription)
    XCTAssertTrue(nano.label.contains("454 MB"), nano.label)
    XCTAssertNotEqual(own.isSelected, nano.isSelected)
    let limit = app.staticTexts["With Cohere Nano, Dictate in the keyboard is off."]
    reveal(limit, in: app)  // under the card, below the fold
    XCTAssertTrue(limit.exists, app.debugDescription)
    shot("settings-advanced-speech-model")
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

  /// Languages are rows to turn on and off; the Settings row shows those on, and the layout is asked only with several.
  func testKeyboardLanguagesArePickAny() {
    openSettingsPage(app, "v2t.keyboard.open", title: "Keyboard")
    let english = app.buttons["v2t.language.en"].firstMatch
    let spanish = app.buttons["v2t.language.es"].firstMatch
    XCTAssertTrue(english.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(app.buttons["v2t.language.fr"].exists, "no Français row: \(app.debugDescription)")
    for gone in ["Speech language", "Suggest in both languages", "Both"] {
      XCTAssertFalse(app.staticTexts[gone].exists || app.buttons[gone].exists, "\(gone) is still a row")
    }
    // a new install listens for English only
    XCTAssertTrue(english.isSelected)
    XCTAssertFalse(spanish.isSelected)
    XCTAssertFalse(app.buttons["v2t.layout"].exists, "a layout choice with one language")
    english.tap()
    XCTAssertTrue(english.isSelected, "the last language turned off")

    spanish.tap()
    XCTAssertTrue(english.isSelected && spanish.isSelected)
    XCTAssertTrue(app.buttons["v2t.layout"].firstMatch.waitForExistence(timeout: 3), "no layout choice with two languages")
    shot("settings-keyboard-languages")
    openSettings(app)
    XCTAssertEqual(app.buttons["v2t.keyboard.open"].label, "Keyboard, English, Español")

    openSettingsPage(app, "v2t.keyboard.open", title: "Keyboard")
    english.tap()
    XCTAssertFalse(app.buttons["v2t.layout"].exists)
    openSettings(app)
    XCTAssertEqual(app.buttons["v2t.keyboard.open"].label, "Keyboard, Español")
  }

  /// What starts a dictation is kept, and the mic key's side is asked only when there is a mic key.
  func testDictateWithOffersTheMicKeyAndItsSide() throws {
    try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "the iPad's keys are fixed")
    app.launchEnvironment["V2T_DICTATE_WITH"] = nil  // the app's own setting
    app.launch()
    let with = app.buttons["settings.dictateWith"].firstMatch, side = app.buttons["settings.micKeySide"].firstMatch
    func pick(_ choice: String, in row: XCUIElement) {
      row.tap()
      app.buttons[choice].firstMatch.tap()
    }
    openSettingsPage(app, "v2t.keyboard.open", title: "Keyboard")
    reveal(with, in: app)
    pick("Hold space", in: with)  // whatever an earlier run left
    XCTAssertTrue(side.waitForNonExistence(timeout: 3), "a side for a mic key that is not there")
    shot("settings-keyboard-dictate-with")
    pick("Space or mic key", in: with)
    XCTAssertTrue(side.waitForExistence(timeout: 3), app.debugDescription)
    pick("Right of space", in: side)
    shot("settings-keyboard-dictate-with-both")

    app.launch()  // kept
    openSettingsPage(app, "v2t.keyboard.open", title: "Keyboard")
    reveal(with, in: app)
    XCTAssertTrue(with.label.contains("Space or mic key"), with.label)
    XCTAssertTrue(side.label.contains("Right of space"), side.label)
    pick("Left of space", in: side)
    pick("Hold space", in: with)
    XCTAssertTrue(side.waitForNonExistence(timeout: 3))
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
