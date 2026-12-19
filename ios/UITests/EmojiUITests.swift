import XCTest

/// The emoji key and v2t's emoji panel in the Simulator: the key's slot, typing an emoji, the categories, a
/// skin tone by long press, the recents, delete and ABC.
@MainActor final class EmojiUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)["key.\(id)"] }
  func emoji(_ e: String) -> XCUIElement { app.descendants(matching: .any)["emoji.\(e)"].firstMatch }
  var field: XCUIElement { app.textFields["v2t.try"] }
  var text: String { field.value as? String ?? "" }

  /// `firstKey` is the key the keyboard opens with: "numbers-1" in a numbers field.
  func launch(globe: String? = nil, skinTone: Int? = nil, firstKey: String = "letters-q") {
    continueAfterFailure = false
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    if let skinTone { app.launchEnvironment["V2T_SKIN_TONE"] = String(skinTone) }
    if let globe { app.launchEnvironment["V2T_PREVIEW_GLOBE"] = globe }
    app.launch()
    // a fresh Simulator clone has not added the keyboard yet: add it once, as KeyboardUITests does
    if !keyboardIsOn(app, timeout: 5) {
      app.terminate()
      allowFullAccess()
      app.launch()
    }
    _ = modelReady(app).waitForExistence(timeout: 120)
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tap()
    // a keyboard extension's first start after an install can take several seconds
    for _ in 0..<8 where !key(firstKey).waitForExistence(timeout: 8) {
      // a fresh Simulator's Apple keyboard first shows a one-time introduction with a Continue button
      let intro = app.buttons["Continue"]
      if intro.exists { intro.tap(); continue }
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() } else { field.tap() }  // no keyboard came up at all (seen after a reinstall)
    }
    XCTAssertTrue(key(firstKey).waitForExistence(timeout: 10), app.debugDescription)
  }

  func waitForText(_ want: String, file: StaticString = #filePath, line: UInt = #line) {
    let settled = Date().addingTimeInterval(3)
    while text != want, Date() < settled { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    XCTAssertEqual(text, want, file: file, line: line)
  }

  /// The emoji key sits after 123, in the globe's slot, when iOS draws its own globe below the keyboard; with
  /// no such globe, v2t's globe comes first.
  func testEmojiKeyTakesTheGlobesSlotWhenIOSDrawsAGlobe() {
    launch()
    shot("50-keyboard-emoji-key")
    XCTAssertTrue(key("emoji").exists)
    XCTAssertEqual(key("emoji").frame.midY, key("space").frame.midY, accuracy: 1)
    XCTAssertLessThan(key("emoji").frame.maxX, key("space").frame.minX)
    if key("globe").exists {
      XCTAssertLessThan(key("globe").frame.maxX, key("emoji").frame.minX)
    } else {
      XCTAssertLessThan(key("page").frame.maxX, key("emoji").frame.minX)
      XCTAssertTrue(app.buttons["Next keyboard"].exists, "no globe from v2t and none from iOS: no way to switch keyboards")
    }
  }

  /// Where iOS draws no globe (Touch ID iPhones, iPads), v2t's globe stays, before the emoji key, and still
  /// hands over to the next keyboard. Forced on here, since the Simulator is a Face ID iPhone.
  func testTheGlobeStaysBeforeTheEmojiKeyWhenIOSDrawsNone() {
    launch(globe: "1")
    XCTAssertTrue(key("globe").waitForExistence(timeout: 5))
    if UIDevice.current.userInterfaceIdiom == .phone {  // the iPad's row starts with the globe, before its page key
      XCTAssertLessThan(key("page").frame.maxX, key("globe").frame.minX)
    }
    XCTAssertLessThan(key("globe").frame.maxX, key("emoji").frame.minX)
    XCTAssertLessThan(key("emoji").frame.maxX, key("space").frame.minX)
    shot("54-keyboard-globe-and-emoji")
    key("emoji").tap()  // the panel covers the keys' globe, so it has its own
    XCTAssertTrue(app.buttons["emoji.globe"].waitForExistence(timeout: 3))
    app.buttons["emoji.abc"].tap()
    key("globe").tap()
    XCTAssertTrue(key("letters-q").waitForNonExistence(timeout: 5), "the globe did not hand over to the next keyboard")
  }

  func testEmojiPanelTypesAnEmojiAndGoesBackToLetters() {
    launch(globe: "0")
    shot("55-keyboard-emoji-only")  // the bottom row with iOS's own globe below the keyboard, as on a Face ID iPhone
    key("letters-h").tap()
    key("letters-i").tap()
    key("emoji").tap()
    XCTAssertTrue(app.descendants(matching: .any)["v2t.emoji"].waitForExistence(timeout: 3))
    app.buttons["emoji.category.smileys"].tap()  // past any recents a previous run left
    XCTAssertTrue(emoji("😀").waitForExistence(timeout: 3))
    shot("51-emoji-panel")
    emoji("😀").tap()
    waitForText("Hi😀")

    app.buttons["emoji.category.flags"].tap()
    XCTAssertEqual(app.staticTexts["emoji.header"].label, "FLAGS")
    XCTAssertTrue(emoji("🏁").waitForExistence(timeout: 3))  // the first flag
    shot("52-emoji-flags")

    XCTAssertFalse(app.buttons["emoji.globe"].exists, "iOS draws the globe below the keyboard here")
    app.buttons["emoji.delete"].tap()
    waitForText("Hi")
    app.buttons["emoji.abc"].tap()
    XCTAssertTrue(key("letters-q").isHittable)
    key("space").tap()
    waitForText("Hi ")
  }

  /// Scrolls the grid until one of `variants` (an emoji in any of its tones) is near the middle, where a
  /// whole picker fits, and returns it.
  func scrollToEmoji(_ variants: [String]) -> XCUIElement? {
    app.buttons["emoji.category.smileys"].tap()
    let width = app.windows.firstMatch.frame.width, y = app.buttons["emoji.abc"].frame.minY - 80
    func find() -> XCUIElement? {
      let all = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", variants.map { "emoji.\($0)" }))
      return (0..<all.count).map { all.element(boundBy: $0) }.first { $0.frame.midX > 100 && $0.frame.midX < width - 150 }
    }
    let origin = app.coordinate(withNormalizedOffset: .zero)
    for _ in 0..<40 where find() == nil {
      // drag the grid 150 pt at a time and hold, so it does not fling past
      origin.withOffset(CGVector(dx: width - 40, dy: y))
        .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: width - 190, dy: y)), withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    return find()
  }

  static let waves = ["👋", "👋🏻", "👋🏼", "👋🏽", "👋🏾", "👋🏿"]

  /// A long press on 👋 offers its skin tones; sliding to the fourth (medium) types 👋🏽, which then leads the
  /// recents and stands in for 👋 in its category.
  func testLongPressPicksASkinToneThatIsRemembered() {
    launch(globe: "0")
    key("emoji").tap()
    app.buttons["emoji.category.smileys"].tap()
    let width = app.windows.firstMatch.frame.width, y = app.buttons["emoji.abc"].frame.minY - 80
    // 👋 in any skin tone (an earlier run may have picked one), near the middle, where the whole picker fits
    func wave() -> XCUIElement? {
      let ids = ["👋", "👋🏻", "👋🏼", "👋🏽", "👋🏾", "👋🏿"].map { "emoji.\($0)" }
      let all = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ids))
      return (0..<all.count).map { all.element(boundBy: $0) }.first { $0.frame.midX > 100 && $0.frame.midX < width - 150 }
    }
    let origin = app.coordinate(withNormalizedOffset: .zero)
    for _ in 0..<40 where wave() == nil {
      // drag the grid 150 pt at a time and hold, so it does not fling past
      origin.withOffset(CGVector(dx: width - 40, dy: y))
        .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: width - 190, dy: y)), withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    let found = wave()
    XCTAssertNotNil(found, "👋 never scrolled into view; the header reads \(app.staticTexts["emoji.header"].label)")
    guard let found else { return }
    // the picker is centred on the emoji, one cell per option: the fourth option is half a cell to its right
    let start = found.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    let medium = found.coordinate(withNormalizedOffset: CGVector(dx: 1.0, dy: 0.5))
    start.press(forDuration: 0.8, thenDragTo: medium, withVelocity: 100, thenHoldForDuration: 0.3)
    waitForText("👋🏽")
    XCTAssertTrue(emoji("👋🏽").exists, "the category still shows the yellow 👋")
    app.buttons["emoji.abc"].tap()
    key("emoji").tap()
    XCTAssertTrue(app.buttons["emoji.category.recents"].isSelected)
    XCTAssertEqual(app.staticTexts["emoji.header"].label, "FREQUENTLY USED")
    XCTAssertTrue(emoji("👋🏽").isHittable)
    shot("53-emoji-recents")
  }

  /// Search: the keys come back and type into the field; a result goes into the document; back returns to
  /// the panel.
  func testSearchTypesIntoTheFieldAndInsertsAResult() {
    launch(globe: "0")
    key("emoji").tap()
    let open = app.buttons["emoji.search.open"]
    XCTAssertEqual(open.label, "Search Emoji")  // titled from the start
    // across the top, above the category's name, as on Apple's iOS 27 emoji keyboard
    XCTAssertGreaterThan(open.frame.width, app.windows.firstMatch.frame.width * 0.9)
    XCTAssertLessThan(open.frame.maxY, app.staticTexts["emoji.header"].frame.minY)
    app.buttons["emoji.search.open"].tap()
    XCTAssertTrue(key("letters-p").waitForExistence(timeout: 3))
    for ch in "pizz" { key("letters-\(ch)").tap() }
    XCTAssertEqual(app.descendants(matching: .any)["emoji.search.field"].value as? String, "pizz")
    XCTAssertFalse(text.contains("piz"), "search typed into the document: \(text)")  // an empty field reads as its placeholder
    let pizza = app.buttons["emoji.result.🍕"]
    XCTAssertTrue(pizza.waitForExistence(timeout: 3))
    shot("56-emoji-search")
    pizza.tap()
    waitForText("🍕")
    key("delete").tap()  // deletes in the field, not the document
    XCTAssertEqual(app.descendants(matching: .any)["emoji.search.field"].value as? String, "piz")
    XCTAssertEqual(text, "🍕")
    key("page").tap()  // the numbers page; a space goes back to letters, as when typing the document
    key("space").tap()
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 3))
    key("delete").tap()
    key("shift").tap()  // search's own shift: a capital in the field, matched case-insensitively
    key("letters-z").tap()
    XCTAssertEqual(app.descendants(matching: .any)["emoji.search.field"].value as? String, "pizZ")
    XCTAssertTrue(app.buttons["emoji.result.🍕"].waitForExistence(timeout: 3))
    app.buttons["emoji.search.back"].tap()
    XCTAssertTrue(app.descendants(matching: .any)["v2t.emoji"].waitForExistence(timeout: 3))
    app.buttons["emoji.abc"].tap()
    key("letters-a").tap()
    waitForText("🍕a")  // lowercase: the shift tapped in search did not reach the document's shift
  }

  /// The bar offers 🍕 after "pizza" in its last slot; tapping it replaces the word.
  func testTheBarOffersTheWordsEmoji() {
    launch(globe: "0")
    for ch in "pizza" { key("letters-\(ch)").tap() }
    let slot = app.buttons["v2t.suggestion.2"]
    let deadline = Date().addingTimeInterval(3)
    while slot.label != "🍕", Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    XCTAssertEqual(slot.label, "🍕")
    shot("57-bar-emoji")
    slot.tap()
    waitForText("🍕 ")
  }

  // MARK: skin tones (#141)

  /// The default skin tone from the app's keyboard settings shows in every emoji with tones: the grid, search
  /// and the suggestion bar. A long press let go without sliding leaves the tones up; a tap types one, which
  /// that emoji keeps over the default while the others stay in it.
  func testTheAppsDefaultToneShowsInEveryEmoji() throws {
    launch(globe: "0", skinTone: 4)  // medium-dark, newer than any tone an earlier run left in the keyboard
    key("emoji").tap()
    let wave = try XCTUnwrap(scrollToEmoji(Self.waves), "👋 never scrolled into view")
    XCTAssertEqual(wave.identifier, "emoji.👋🏾", "the app's default tone did not reach the keyboard")
    XCTAssertTrue(emoji("🤚🏾").exists, "🤚 is not in the default tone")
    shot("62-emoji-default-tone-grid")
    wave.press(forDuration: 0.8)
    XCTAssertTrue(app.descendants(matching: .any)["emoji.tones"].waitForExistence(timeout: 3), "the tones closed when the finger lifted")
    shot("60-emoji-tone-picker")
    app.descendants(matching: .any)["emoji.tone.1"].tap()  // 👋🏻
    waitForText("👋🏻")
    XCTAssertTrue(emoji("👋🏻").waitForExistence(timeout: 3), "👋 did not keep the tone picked for it")
    XCTAssertTrue(emoji("🤚🏾").exists, "picking 👋's tone changed 🤚")

    app.buttons["emoji.search.open"].tap()
    for ch in "thumb" { key("letters-\(ch)").tap() }
    XCTAssertTrue(app.buttons["emoji.result.👍🏾"].waitForExistence(timeout: 3), "search offered another tone of 👍")
    app.buttons["emoji.search.back"].tap()
    app.buttons["emoji.abc"].tap()
    for ch in " clap" { ch == " " ? key("space").tap() : key("letters-\(ch)").tap() }
    let slot = app.buttons["v2t.suggestion.2"]
    let deadline = Date().addingTimeInterval(3)
    while slot.label != "👏🏾", Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    XCTAssertEqual(slot.label, "👏🏾", "the bar offered another tone of 👏")
  }

  /// A long press on 🤝 opens the two-person picker, which stays up: a tone for each hand, then the preview
  /// types the pair, which the grid shows from then on.
  func testTwoPeopleGetAToneEach() throws {
    launch(globe: "0", skinTone: 0)
    key("emoji").tap()
    let hands = try XCTUnwrap(scrollToEmoji(["🤝"]), "🤝 never scrolled into view")
    hands.press(forDuration: 0.8)
    XCTAssertTrue(app.descendants(matching: .any)["emoji.pair"].waitForExistence(timeout: 3))
    app.descendants(matching: .any)["emoji.pair.0.1"].tap()
    app.descendants(matching: .any)["emoji.pair.1.5"].tap()
    let preview = app.descendants(matching: .any)["emoji.pair.preview"]
    XCTAssertEqual(preview.label, "🫱🏻\u{200D}🫲🏿")
    shot("63-emoji-pair-picker")
    preview.tap()
    waitForText("🫱🏻\u{200D}🫲🏿")
    XCTAssertFalse(app.descendants(matching: .any)["emoji.pair"].exists)
    XCTAssertTrue(emoji("🫱🏻\u{200D}🫲🏿").waitForExistence(timeout: 3), "the grid still shows the yellow 🤝")
  }

  // MARK: browsing every emoji (#384)

  var panel: XCUIElement { app.descendants(matching: .any)["v2t.emoji"] }
  var header: String { app.staticTexts["emoji.header"].label }
  var expand: XCUIElement { app.buttons["emoji.expand"] }

  /// Waits for the panel's top edge to settle where `want` says, the keyboard's height being the host's to change.
  func waitForPanelTop(_ want: (CGFloat) -> Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    let deadline = Date().addingTimeInterval(3)
    while !want(panel.frame.minY), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    XCTAssertTrue(want(panel.frame.minY), "\(message): the panel's top is at \(panel.frame.minY)", file: file, line: line)
  }

  /// A swipe up on the grid expands the panel into a taller browser that scrolls up and down, each category
  /// under its name, on the category that was in view; the category buttons jump through it, an emoji types,
  /// search opens and comes back to it, and a swipe down from the search row puts the strip back. The
  /// chevron does the same as the swipes.
  func testSwipingUpBrowsesEveryEmojiByCategory() {
    launch(globe: "0")
    key("emoji").tap()
    XCTAssertTrue(panel.waitForExistence(timeout: 3))
    app.buttons["emoji.category.smileys"].tap()
    XCTAssertEqual(expand.label, "Show all emoji")
    let stripTop = panel.frame.minY, stripHeight = app.descendants(matching: .any)["emoji.grid"].frame.height
    shot("64-emoji-strip")

    app.descendants(matching: .any)["emoji.grid"].swipeUp()
    waitForPanelTop({ $0 < stripTop - 100 }, "the swipe up did not make the keyboard taller")
    XCTAssertEqual(expand.label, "Show fewer emoji")
    XCTAssertEqual(header, "SMILEYS & PEOPLE", "expanding left the category that was in view")
    let grid = app.descendants(matching: .any)["emoji.grid"]
    XCTAssertGreaterThan(grid.frame.height, stripHeight + 100)
    XCTAssertTrue(emoji("😀").isHittable)
    shot("65-emoji-browse")

    app.buttons["emoji.category.animals"].tap()
    XCTAssertEqual(header, "ANIMALS & NATURE")
    XCTAssertTrue(emoji("🐵").isHittable, "the animals button did not bring the first animal into view")
    XCTAssertEqual(emoji("🐵").frame.minY, grid.frame.minY, accuracy: 2, "the first animal is not at the grid's top")
    shot("66-emoji-browse-animals")
    emoji("🐵").tap()
    waitForText("🐵")
    // the category's own title sits just above its first row: pulled down a little, it shows there
    let top = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
    top.press(forDuration: 0.05, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .slow, thenHoldForDuration: 0.3)
    let title = app.staticTexts["emoji.section.animals"]
    XCTAssertTrue(title.waitForExistence(timeout: 3), "the category has no title in the grid")
    XCTAssertLessThanOrEqual(title.frame.maxY, emoji("🐵").frame.minY + 1)
    XCTAssertTrue(expand.label == "Show fewer emoji", "a pull down in the middle of the list collapsed the browser")
    shot("68-emoji-browse-title")

    // it scrolls up and down, and the name above follows: animals and nature is 18 rows, more than one swipe
    for _ in 0..<8 where ["SMILEYS & PEOPLE", "ANIMALS & NATURE"].contains(header) {
      grid.swipeUp()
      RunLoop.current.run(until: Date().addingTimeInterval(1))  // the fling settles
    }
    XCTAssertFalse(["SMILEYS & PEOPLE", "ANIMALS & NATURE"].contains(header), "the grid did not scroll down the categories")
    XCTAssertEqual(expand.label, "Show fewer emoji", "scrolling up the list collapsed the browser")

    app.buttons["emoji.search.open"].tap()  // search from the browser, and back to it
    XCTAssertTrue(key("letters-p").waitForExistence(timeout: 3))
    app.buttons["emoji.search.back"].tap()
    XCTAssertTrue(panel.waitForExistence(timeout: 3))
    waitForPanelTop({ $0 < stripTop - 100 }, "search did not come back to the browser")

    // a drag of 120 pt down from the search row (swipeDown on the 36 pt row moves too little to count)
    let row = app.buttons["emoji.search.open"].coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
    row.press(forDuration: 0.05, thenDragTo: row.withOffset(CGVector(dx: 0, dy: 120)), withVelocity: .fast, thenHoldForDuration: 0)
    waitForPanelTop({ abs($0 - stripTop) < 2 }, "the swipe down did not collapse the browser")
    XCTAssertEqual(expand.label, "Show all emoji")
    XCTAssertEqual(grid.frame.height, stripHeight, accuracy: 1)

    expand.tap()  // the swipes' visible twin
    waitForPanelTop({ $0 < stripTop - 100 }, "the chevron did not expand the panel")
    expand.tap()
    waitForPanelTop({ abs($0 - stripTop) < 2 }, "the chevron did not collapse the panel")
    app.buttons["emoji.abc"].tap()
    XCTAssertTrue(key("letters-q").isHittable)
  }

  /// With recents, a pull down from the top of the expanded grid collapses it back onto the recents, not the
  /// first category (roborev 20410: the overscroll above the first row named smileys).
  func testPullingDownOverTheRecentsCollapsesOntoThem() {
    launch(globe: "0")
    key("emoji").tap()
    XCTAssertTrue(panel.waitForExistence(timeout: 3))
    app.buttons["emoji.category.smileys"].tap()
    emoji("😀").tap()  // a recent
    waitForText("😀")
    app.buttons["emoji.abc"].tap()
    key("emoji").tap()
    XCTAssertEqual(header, "FREQUENTLY USED")
    let stripTop = panel.frame.minY
    expand.tap()
    waitForPanelTop({ $0 < stripTop - 100 }, "the chevron did not expand the panel")
    XCTAssertEqual(header, "FREQUENTLY USED")
    let grid = app.descendants(matching: .any)["emoji.grid"]
    // a slow pull of 200 pt from the first rows, held a moment before letting go, as a hand pulls a sheet down
    let top = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
    top.press(forDuration: 0.05, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 200)), withVelocity: .slow, thenHoldForDuration: 0.2)
    waitForPanelTop({ abs($0 - stripTop) < 2 }, "the pull down did not collapse the browser")
    XCTAssertEqual(header, "FREQUENTLY USED", "collapsing left the recents")
    XCTAssertTrue(app.buttons["emoji.category.recents"].isSelected)
  }

  /// In the browser a long press on 👋 still offers its skin tones, and the one picked types.
  func testSkinTonesWorkInTheBrowser() throws {
    launch(globe: "0", skinTone: 0)
    key("emoji").tap()
    XCTAssertTrue(panel.waitForExistence(timeout: 3))
    expand.tap()
    app.buttons["emoji.category.smileys"].tap()
    let grid = app.descendants(matching: .any)["emoji.grid"]
    func wave() -> XCUIElement? {
      let all = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", Self.waves.map { "emoji.\($0)" }))
      return (0..<all.count).map { all.element(boundBy: $0) }.first { $0.isHittable && $0.frame.minY > grid.frame.minY + 60 }
    }
    let start = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
    for _ in 0..<30 where wave() == nil {  // drag up 120 pt at a time and hold, so it does not fling past
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -120)), withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    let found = try XCTUnwrap(wave(), "👋 never scrolled into view; the header reads \(header)")
    found.press(forDuration: 0.8)
    XCTAssertTrue(app.descendants(matching: .any)["emoji.tones"].waitForExistence(timeout: 3))
    shot("67-emoji-browse-tones")
    app.descendants(matching: .any)["emoji.tone.3"].tap()  // 👋🏽
    waitForText("👋🏽")
  }

  // MARK: emoji search in a numbers field (#138)

  /// In a numbers-and-punctuation field the keys open on numbers. Emoji search brings the letters, and they
  /// stay when the app then changes the field's text (this one adds a "#" after each change): that change
  /// used to send the keys back to numbers mid-query.
  func testEmojiSearchKeepsItsLettersInANumbersField() {
    app.launchEnvironment["V2T_TRY_KEYBOARD"] = "numbers"
    launch(globe: "0", firstKey: "numbers-1")
    XCTAssertFalse(key("letters-q").exists, "a numbers field opened on letters")
    key("emoji").tap()
    app.buttons["emoji.search.open"].tap()
    XCTAssertTrue(key("letters-p").waitForExistence(timeout: 3))
    for ch in "pizz" { key("letters-\(ch)").tap() }
    let pizza = app.buttons["emoji.result.🍕"]
    XCTAssertTrue(pizza.waitForExistence(timeout: 3))
    pizza.tap()
    waitForText("🍕#")  // the app's own change, which iOS reports to the keyboard
    XCTAssertTrue(key("letters-a").exists, "the keys went back to numbers while search was open")
    key("letters-a").tap()
    XCTAssertEqual(app.descendants(matching: .any)["emoji.search.field"].value as? String, "pizza")
    shot("58-emoji-search-numbers-field")
    app.buttons["emoji.search.back"].tap()
    XCTAssertTrue(app.descendants(matching: .any)["v2t.emoji"].waitForExistence(timeout: 3))
  }
}
