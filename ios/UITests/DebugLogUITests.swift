import XCTest

/// The keyboard debug log (#162) end to end: the app's switch turns it on, the keyboard shows its red dot and
/// records typing, a swipe, a correction and its revert and a suggestion tap, and the app then shows a log to
/// export. The log it leaves in the Simulator's App Group is what `ios/tools/kb_log_report.py` was tried on.
@MainActor final class DebugLogUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)["key.\(id)"] }
  var field: XCUIElement { app.textFields["v2t.try"] }
  var text: String { field.value as? String ?? "" }
  var logSwitch: XCUIElement { app.switches["settings.debugLog"] }

  func launch() {
    continueAfterFailure = false
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_RESET_DICTIONARY"] = "1"
    app.launchEnvironment["V2T_RESET_KEYBOARD_LOG"] = "1"
    app.launch()
    // a fresh Simulator clone has not added the keyboard yet: add it once, as KeyboardUITests does
    if !keyboardIsOn(app, timeout: 5) {
      app.terminate()
      allowFullAccess()
      app.launch()
    }
    _ = modelReady(app).waitForExistence(timeout: 120)
  }

  /// Scrolls the list until `element` sits clear of the bottom edge: `reveal` stops at a row that is only just
  /// on screen, where a tap lands on the home indicator.
  func scrollIntoView(_ element: XCUIElement) {
    let bottom = app.windows.firstMatch.frame.maxY - 120
    for _ in 0..<8 where !(element.exists && element.isHittable && element.frame.maxY < bottom) { app.swipeUp(velocity: .slow) }
  }

  /// Settings › Developer, the debug log scrolled into view.
  func scrollToDebugging() {
    openDeveloper(app)
    scrollIntoView(logSwitch)
    XCTAssertTrue(logSwitch.waitForExistence(timeout: 5), app.debugDescription)
  }

  /// The Log row's text ("Log", then "Empty" or a size), however SwiftUI exposes the LabeledContent.
  var logSize: String {
    let row = app.descendants(matching: .any)["settings.debugLogSize"].firstMatch
    guard row.waitForExistence(timeout: 5) else { return "" }
    return "\(row.label) \(row.value as? String ?? "") " + row.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
  }

  func flip(_ s: XCUIElement) { s.switches.firstMatch.exists ? s.switches.firstMatch.tap() : s.tap() }

  func openKeyboard() {
    backHome(app)
    revealAbove(field, in: app)
    // a tap while the list still glides after the swipe can miss the field: tap until a keyboard shows
    for _ in 0..<3 where !(key("letters-q").exists || app.keyboards.firstMatch.exists) {
      field.tap()
      _ = key("letters-q").waitForExistence(timeout: 2) || app.keyboards.firstMatch.waitForExistence(timeout: 1)
    }
    for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 3) {
      // a fresh Simulator shows Apple's keyboard tips first; each has a Continue button over the globe
      let tip = app.buttons["Continue"].firstMatch
      if tip.exists { tip.tap(); continue }
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() }
    }
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 10), app.debugDescription)
  }

  func waitForText(_ want: String) {
    let settled = Date().addingTimeInterval(3)
    while text != want, Date() < settled { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    XCTAssertEqual(text, want)
  }

  func testSwitchDotAndRecording() {
    launch()
    // whatever happens, the log is off again for the tests after this one
    addTeardownBlock { @MainActor in
      let app = XCUIApplication.v2t()
      app.terminate()
      app.launchEnvironment["V2T_KEYBOARD_LOG_OFF"] = "1"  // off, its file kept for kb_log_report.py
      app.launch()
      app.terminate()
    }
    scrollToDebugging()
    XCTAssertEqual(logSwitch.value as? String, "0", "off by default")
    XCTAssertTrue(logSize.contains("Empty"), "log row: \(logSize)")
    flip(logSwitch)
    XCTAssertEqual(logSwitch.value as? String, "1")
    XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'On until'")).firstMatch.exists)
    shot("20-debug-log-switch-on")

    // the keyboard: its dot shows, and what is typed is recorded
    openKeyboard()
    XCTAssertTrue(app.descendants(matching: .any)["v2t.debugLog"].waitForExistence(timeout: 5), "no debug log dot in the bar")
    for ch in "teh" { key("letters-\(ch)").tap() }
    key("space").tap()
    waitForText("The ")
    key("delete").tap()
    let original = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'v2t.suggestion.' AND label == '“Teh”'")).firstMatch
    XCTAssertTrue(original.waitForExistence(timeout: 3))
    original.tap()
    waitForText("Teh ")
    for ch in "keyb" { key("letters-\(ch)").tap() }
    let keyboard = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'v2t.suggestion.' AND label == 'keyboard'")).firstMatch
    XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
    keyboard.tap()
    waitForText("Teh keyboard ")
    let start = key("letters-t").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    let end = key("letters-o").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    start.press(forDuration: 0.05, thenDragTo: end, withVelocity: 600, thenHoldForDuration: 0.05)
    let swiped = Date().addingTimeInterval(3)
    while text == "Teh keyboard ", Date() < swiped { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    XCTAssertNotEqual(text, "Teh keyboard ", "the swipe typed nothing")
    shot("21-debug-log-dot-in-bar")
    // the keyboard writes what it holds within a second; closing the app then takes the keyboard down. Not the
    // bar's hide button: in the Simulator that turns on iOS's keyboard minimisation, which parks the keyboard
    // below the screen for every test after this one
    sleep(2)
    app.terminate()
    app.launchEnvironment["V2T_RESET_KEYBOARD_LOG"] = nil  // keep the log just made
    app.launch()

    // the app now has a log to export; then the switch goes off again for the other tests
    scrollToDebugging()
    XCTAssertFalse(logSize.contains("Empty"), "nothing was recorded; log row: \(logSize)")
    XCTAssertTrue(app.buttons["settings.debugLogExport"].isEnabled)
    shot("22-debug-log-recorded")
    flip(logSwitch)
    XCTAssertEqual(logSwitch.value as? String, "0")
  }

  /// The keyboard's log lines, read from the App Group: the Simulator keeps its folders where a test can read them.
  func logLines() throws -> [[String: Any]] {
    let home = URL(fileURLWithPath: NSHomeDirectory())  // …/data/Containers/Data/Application/<id>
    let groups = home.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "Shared/AppGroup")
    let files = try FileManager.default.contentsOfDirectory(at: groups, includingPropertiesForKeys: nil)
      .map { $0.appending(path: "KeyboardLog/keyboard.jsonl") }.filter { FileManager.default.fileExists(atPath: $0.path) }
    let file = try XCTUnwrap(files.first, "no keyboard log under \(groups.path)")
    return try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
      .compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
  }

  /// A tap taken by another gesture recogniser before the keys see it, as iOS can: the log says so.
  func testALostTapIsReported() throws {
    app.launchEnvironment["V2T_PLANT_LOST_TOUCH"] = "letters-x"
    launch()
    addTeardownBlock { @MainActor in
      let app = XCUIApplication.v2t()
      app.terminate()
      app.launchEnvironment["V2T_KEYBOARD_LOG_OFF"] = "1"
      app.launch()
      app.terminate()
    }
    scrollToDebugging()
    flip(logSwitch)
    openKeyboard()
    for ch in "nexxt" { key("letters-\(ch)").tap() }  // the first x never reaches the keys
    waitForText("Next")
    sleep(2)  // the lost tap is looked at again half a second after it lifts, and the log written within a second

    let lines = try logLines()
    func all(_ e: String) -> [[String: Any]] { lines.filter { $0["e"] as? String == e } }
    let lost = all("lost")
    XCTAssertEqual(lost.count, 1)
    XCTAssertTrue((lost.first?["by"] as? String ?? "").contains("TouchThief"), "\(lost)")
    // a lost tap's line is written once it is known to be lost, after its neighbours': by the time each lifted
    let touches = all("touch").filter { !($0["reached"] is NSNull) }.sorted { ($0["t"] as? Double ?? 0) < ($1["t"] as? Double ?? 0) }
    XCTAssertEqual(touches.map { $0["reached"] as? Bool }, [true, true, false, true, true])
    XCTAssertEqual(all("down").count, 4)
    let letters = all("drawn").filter { $0["kind"] as? String == "key" }
    XCTAssertEqual(letters.count, 4)
    XCTAssertEqual(letters.map { $0["fromEdit"] is Double }, [true, true, true, true])
    let gates = all("edge-gates").first.map { "\($0)" } ?? "none"
    let numbers = letters.map { "fromLift \($0["fromLift"] ?? "-") fromEdit \($0["fromEdit"] ?? "-") spare \($0["spare"] ?? "-") updates \($0["updates"] ?? "-") missed \($0["missed"] ?? "-")" }
    print("v2t-drawn \(gates)\n" + numbers.joined(separator: "\n"))
  }

  /// Keep it on (#281): the log runs with no 24-hour limit, and the choice is remembered when the log is next
  /// turned on, across launches.
  func testKeepItOn() {
    launch()
    addTeardownBlock { @MainActor in
      let app = XCUIApplication.v2t()
      app.terminate()
      app.launchEnvironment["V2T_KEYBOARD_LOG_OFF"] = "1"  // off, and Keep it on back to its default
      app.launch()
      app.terminate()
    }
    let keep = app.switches["settings.debugLogKeptOn"]
    let note = app.staticTexts["settings.debugLogUntil"]
    scrollToDebugging()
    XCTAssertEqual(keep.value as? String, "0", "Keep it on is off by default")
    flip(logSwitch)
    XCTAssertTrue(note.waitForExistence(timeout: 3))
    XCTAssertTrue(note.label.hasPrefix("On until "), note.label)
    XCTAssertFalse(note.label.contains("turn it off"), note.label)
    flip(keep)
    XCTAssertEqual(keep.value as? String, "1")
    XCTAssertTrue(note.label.hasPrefix("On until you turn it off"), note.label)
    shot("23-debug-log-kept-on")
    flip(logSwitch)
    XCTAssertEqual(logSwitch.value as? String, "0")
    XCTAssertFalse(note.exists)

    app.terminate()
    app.launchEnvironment["V2T_RESET_KEYBOARD_LOG"] = nil
    app.launch()
    scrollToDebugging()
    XCTAssertEqual(keep.value as? String, "1", "Keep it on was not remembered")
    flip(logSwitch)
    XCTAssertTrue(note.waitForExistence(timeout: 3))
    XCTAssertTrue(note.label.hasPrefix("On until you turn it off"), note.label)
  }
}
