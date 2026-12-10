import XCTest

/// The keyboard-to-app dictation loop in the Simulator with a synthetic clip (V2T_FIXTURE_AUDIO) standing in for
/// the microphone: Full Access on, the mic session warm, then the keyboard's mic key starts and stops a
/// dictation that the app transcribes on the device and the keyboard types.
@MainActor final class DictationUITests: XCTestCase {
  static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appending(path: "../build/fixtures/dictation-en.wav").standardized.path()

  func testKeyboardMicDictatesThroughTheApp() throws {
    continueAfterFailure = false
    XCTAssertTrue(FileManager.default.fileExists(atPath: Self.fixture), "run ios/setup.sh to make \(Self.fixture)")
    allowFullAccess()

    let app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_FIXTURE_AUDIO"] = Self.fixture
    app.launch()
    downloadModelIfNeeded(app)
    let ready = modelReady(app)
    shot("11-model-ready")

    // a replacement the dictation must pass through: "simulator" is in the fixture clip
    let dictionary = app.buttons["Dictionary"]
    reveal(dictionary, in: app)
    dictionary.tap()
    if !app.staticTexts["iPhone Simulator"].waitForExistence(timeout: 2) {
      typeWithAppleKeyboard("simulator", into: app.textFields["v2t.dict.heard"], app: app)
      app.textFields["v2t.dict.written"].tap()
      app.textFields["v2t.dict.written"].typeText("iPhone Simulator")
      app.buttons["v2t.dict.addReplacement"].tap()
    }
    XCTAssertTrue(app.staticTexts["iPhone Simulator"].waitForExistence(timeout: 5))
    app.terminate()
    app.launch()
    XCTAssertTrue(ready.waitForExistence(timeout: 120))

    let warm = app.switches["v2t.warm"].firstMatch
    reveal(warm, in: app)
    XCTAssertTrue(warm.waitForExistence(timeout: 5))
    // a tap on a row that is still settling can miss: tap until the switch reads on, then let the stop row appear
    func isOn() -> Bool { "\(warm.value ?? "")" == "1" }
    for _ in 0..<3 where !isOn() {
      warm.switches.firstMatch.exists ? warm.switches.firstMatch.tap() : warm.tap()
      let until = Date().addingTimeInterval(3)
      while !isOn(), Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
    }
    XCTAssertTrue(isOn(), "mic-ready switch never turned on")
    sleep(1)  // the stop row is added once the session state publishes; revealing before that scrolls past it
    let stopMic = app.buttons["v2t.stopMic"]
    reveal(stopMic, in: app)
    XCTAssertTrue(stopMic.waitForExistence(timeout: 5), app.debugDescription)
    shot("12-mic-session-on")

    let field = app.textFields["v2t.try"]
    revealAbove(field, in: app)  // revealing the stop row scrolled it away, maybe to under the navigation bar
    sleep(1)  // let the list settle, or the tap lands on whatever scrolled under it
    let key = { (id: String) in app.descendants(matching: .any)["key.\(id)"] }
    // an earlier test may have left Apple's keyboard up: step through the keyboards to v2t's, as a user would.
    // On a full-suite run the first focus sometimes raises no keyboard at all, so focus again once.
    for _ in 0..<2 where !key("letters-q").exists {
      field.tap()
      for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 3) {
        // a fresh Simulator's Apple keyboard first shows a one-time introduction with a Continue button, as in EmojiUITests
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); continue }
        if app.buttons["Next keyboard"].exists { app.buttons["Next keyboard"].tap() }
      }
    }
    let mic = key("mic")
    XCTAssertTrue(mic.waitForExistence(timeout: 10), app.debugDescription)
    let letter = key("letters-q")
    XCTAssertTrue(letter.isHittable)
    let typingRow = letter.frame
    let micRow = mic.frame
    shot("12b-keyboard-v2t-mic")
    mic.tap()
    // The strip replaces the keys; Done stops the recording and types the text.
    let done = app.buttons["v2t.recording.done"]
    XCTAssertTrue(done.waitForExistence(timeout: 10), app.debugDescription)
    let recordingStatus = app.staticTexts["v2t.recording.status"]
    XCTAssertTrue(recordingStatus.waitForExistence(timeout: 5))
    // A compact row centred in a full-height panel is still too high on screen.
    // The iPhone timer belongs where the bottom row of typing keys was.
    if UIDevice.current.userInterfaceIdiom == .phone {
      XCTAssertTrue((micRow.minY...micRow.maxY).contains(recordingStatus.frame.midY),
                    "the recording strip did not move down to the old mic row")
    } else {
      XCTAssertLessThan(recordingStatus.frame.minY, typingRow.minY, "the iPad no longer shows its full panel")
    }
    sleep(1)
    shot("13-listening")
    done.tap()
    let deadline = Date().addingTimeInterval(120)
    while ((field.value as? String) ?? "").lowercased().contains("keyboard") == false, Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    }
    // the keyboard stays ready for the next dictation (#282), saying how long the wait after Done took. The app sends
    // the text before it reports idle, so the strip comes once the recording panel closes, just after the text
    let status = app.staticTexts["v2t.history.status"]
    XCTAssertTrue(status.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(status.label.hasPrefix("Done in "), "no 'Done in' once the text was typed: \(status.label)")
    XCTAssertTrue(app.buttons["v2t.history.dictate"].isHittable, "no mic to dictate again after Done")
    XCTAssertFalse(letter.isHittable, "the letters came back instead of the ready strip")
    shot("14-dictated-text")
    XCTAssertTrue(((field.value as? String) ?? "").lowercased().contains("keyboard"), "field: \(field.value ?? "nil")")
    app.buttons["v2t.history.keys"].tap()
    XCTAssertTrue(letter.waitForExistence(timeout: 3) && letter.isHittable, "the keyboard key did not bring the letters back")
    XCTAssertEqual(letter.frame.minY, typingRow.minY, accuracy: 1, "the keyboard key did not restore the typing keyboard's height")
    XCTAssertTrue(((field.value as? String) ?? "").contains("iPhone Simulator"), "replacement not applied: \(field.value ?? "nil")")

    // the keyboard has now opened with Full Access, so both setup steps read done after a relaunch
    app.terminate()
    app.launch()
    XCTAssertTrue(app.staticTexts["Done: the v2t keyboard is on."].waitForExistence(timeout: 10))
    shot("15-setup-done")

    // History keeps what was heard beside the text the dictionary changed
    let history = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'History'")).firstMatch
    reveal(history, in: app)
    history.tap()
    let heard = app.buttons["v2t.history.heard"].firstMatch  // closed by default: open the newest card's
    XCTAssertTrue(heard.waitForExistence(timeout: 5), app.debugDescription)
    heard.tap()
    XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Heard: '")).firstMatch.waitForExistence(timeout: 5))
    shot("16-history-heard")
  }

  /// With no warm session the keyboard records and transcribes by itself (#243): the mic key shows the recording strip
  /// instead of opening v2t, Done types the text with the dictionary's replacement, and History keeps it. The clip
  /// stands in for the keyboard's microphone (V2T_KEYBOARD_FIXTURE_AUDIO), so the Simulator never records the room.
  func testKeyboardMicDictatesByItselfWithNoSession() throws {
    continueAfterFailure = false
    XCTAssertTrue(FileManager.default.fileExists(atPath: Self.fixture), "run ios/setup.sh to make \(Self.fixture)")
    allowFullAccess()

    let app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_KEYBOARD_FIXTURE_AUDIO"] = Self.fixture
    app.launchEnvironment["V2T_KEYBOARD_RECORDS_ITSELF"] = "1"  // the in-keyboard recorder, off by default (#280)
    app.launch()
    downloadModelIfNeeded(app)
    let dictionary = app.buttons["Dictionary"]
    reveal(dictionary, in: app)
    dictionary.tap()
    if !app.staticTexts["iPhone Simulator"].waitForExistence(timeout: 2) {
      typeWithAppleKeyboard("simulator", into: app.textFields["v2t.dict.heard"], app: app)
      app.textFields["v2t.dict.written"].tap()
      app.textFields["v2t.dict.written"].typeText("iPhone Simulator")
      app.buttons["v2t.dict.addReplacement"].tap()
    }
    XCTAssertTrue(app.staticTexts["iPhone Simulator"].waitForExistence(timeout: 5))
    app.terminate()
    app.launch()  // no mic session: the switch stays off
    XCTAssertTrue(modelReady(app).waitForExistence(timeout: 120))
    let warm = app.switches["v2t.warm"].firstMatch
    reveal(warm, in: app)
    XCTAssertEqual("\(warm.value ?? "")", "0", "the mic session is on; this test is for the keyboard on its own")

    let field = app.textFields["v2t.try"]
    revealAbove(field, in: app)
    sleep(1)
    let key = { (id: String) in app.descendants(matching: .any)["key.\(id)"] }
    for _ in 0..<2 where !key("letters-q").exists {
      field.tap()
      for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 3) {
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); continue }
        if app.buttons["Next keyboard"].exists { app.buttons["Next keyboard"].tap() }
      }
    }
    let mic = key("mic")
    XCTAssertTrue(mic.waitForExistence(timeout: 10), app.debugDescription)
    sleep(2)  // the keyboard readies its microphone and starts loading the model as it appears
    mic.tap()
    let done = app.buttons["v2t.recording.done"]
    XCTAssertTrue(done.waitForExistence(timeout: 10), "no recording strip: \(app.debugDescription)")
    XCTAssertFalse(app.buttons["Stop and stay here"].exists, "the mic key opened v2t instead of recording in the keyboard")
    sleep(4)  // the clip is about 3 s
    shot("21-keyboard-recording-by-itself")
    done.tap()
    let deadline = Date().addingTimeInterval(180)  // the keyboard's first load of the model on the Simulator's CPU
    while !((field.value as? String) ?? "").contains("iPhone Simulator"), Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    }
    shot("22-keyboard-dictated-by-itself")
    let typed = (field.value as? String) ?? ""
    XCTAssertTrue(typed.lowercased().contains("keyboard"), "field: \(typed)")
    XCTAssertTrue(typed.contains("iPhone Simulator"), "replacement not applied: \(typed)")
    // ready for the next one (#282), with this dictation first among the recent ones: the keyboard reads its own inbox
    XCTAssertTrue(app.buttons["v2t.history.dictate"].waitForExistence(timeout: 5), "no ready strip after Done")
    app.buttons["v2t.history.open"].tap()  // the strip's clock opens the list
    let newest = app.descendants(matching: .any)["v2t.history.0"]
    XCTAssertTrue(newest.waitForExistence(timeout: 3) && newest.label.contains("iPhone Simulator"), "newest: \(newest.label)")
    app.buttons["v2t.history.keys"].tap()
    XCTAssertTrue(key("letters-q").waitForExistence(timeout: 5), "the typing keyboard did not come back from the ready strip")

    // History keeps it: the app takes the keyboard's dictations when it comes forward
    app.terminate()
    app.launch()
    let history = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'History'")).firstMatch
    reveal(history, in: app)
    history.tap()
    let card = app.buttons.matching(NSPredicate(format: "identifier == 'v2t.history.text' AND label CONTAINS 'iPhone Simulator'")).firstMatch
    XCTAssertTrue(card.waitForExistence(timeout: 10), app.debugDescription)
    shot("23-history-keyboard-dictation")
  }

  /// Leaving mid-dictation keeps it (#273): the keyboard records by itself, then the user goes home before Done, which
  /// closes the keyboard. The dictation used to be cancelled with nothing kept; now it reaches History, transcribed by
  /// the keyboard or, if iOS ended the keyboard first, by the app as it comes back.
  func testLeavingMidDictationKeepsItInHistory() throws {
    continueAfterFailure = false
    XCTAssertTrue(FileManager.default.fileExists(atPath: Self.fixture), "run ios/setup.sh to make \(Self.fixture)")
    allowFullAccess()

    let app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_KEYBOARD_FIXTURE_AUDIO"] = Self.fixture
    app.launchEnvironment["V2T_KEYBOARD_RECORDS_ITSELF"] = "1"  // the in-keyboard recorder, off by default (#280)
    app.launch()
    downloadModelIfNeeded(app)
    app.terminate()
    app.launch()  // no mic session: the keyboard records by itself
    XCTAssertTrue(modelReady(app).waitForExistence(timeout: 120))
    // History may hold earlier keyboard dictations: this one must add an entry, not find an old card
    let history = { app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'History'")).firstMatch }
    reveal(history(), in: app)
    let before = Int(history().label.filter(\.isNumber)) ?? -1
    XCTAssertGreaterThanOrEqual(before, 0, history().label)

    let field = app.textFields["v2t.try"]
    revealAbove(field, in: app)
    sleep(1)
    let key = { (id: String) in app.descendants(matching: .any)["key.\(id)"] }
    for _ in 0..<2 where !key("letters-q").exists {
      field.tap()
      for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 3) {
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); continue }
        if app.buttons["Next keyboard"].exists { app.buttons["Next keyboard"].tap() }
      }
    }
    let mic = key("mic")
    XCTAssertTrue(mic.waitForExistence(timeout: 10), app.debugDescription)
    sleep(2)  // the keyboard readies its microphone and starts loading the model as it appears
    mic.tap()
    XCTAssertTrue(app.buttons["v2t.recording.done"].waitForExistence(timeout: 10), "no recording strip: \(app.debugDescription)")
    XCTAssertFalse(app.buttons["Stop and stay here"].exists, "the mic key opened v2t instead of recording in the keyboard")
    sleep(4)  // the clip is about 3 s
    shot("30-recording-before-leaving")

    XCUIDevice.shared.press(.home)  // leave mid-dictation: the keyboard closes with the recording under way
    sleep(5)
    shot("31-home-after-leaving")
    // the app and its keyboard ended, as iOS may do to a closed keyboard: whatever was kept must survive that
    app.terminate()
    app.launch()
    let entry = history()
    reveal(entry, in: app)
    let added = NSPredicate(format: "label == %@", "History (\(before + 1))")
    let grew = XCTWaiter.wait(for: [expectation(for: added, evaluatedWith: entry)], timeout: 30) == .completed
    entry.tap()
    _ = app.descendants(matching: .any)["v2t.history.unfinished"].waitForExistence(timeout: 3)
    shot("32-history-on-return")
    XCTAssertTrue(grew, "the dictation never reached History: it still holds \(before)")
    // the newest card is this dictation, transcribed by the keyboard or by the app on return
    let newest = app.buttons.matching(identifier: "v2t.history.text").firstMatch
    let transcribed = NSPredicate(format: "exists == true AND label CONTAINS[c] 'keyboard'")
    XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: transcribed, evaluatedWith: newest)], timeout: 180), .completed,
                   "the dictation was never transcribed: \(app.debugDescription)")
    shot("33-history-kept-after-leaving")
  }

  /// Raises the v2t keyboard on `field`, stepping past Apple's keyboard and its one-time tips, as a user would.
  private func v2tKeyboard(on field: XCUIElement, in app: XCUIApplication) {
    let q = app.descendants(matching: .any)["key.letters-q"]
    for _ in 0..<2 where !q.exists {
      field.tap()
      for _ in 0..<5 where !q.waitForExistence(timeout: 3) {
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); continue }
        if app.buttons["Next keyboard"].exists { app.buttons["Next keyboard"].tap() }
      }
    }
    XCTAssertTrue(app.descendants(matching: .any)["key.mic"].waitForExistence(timeout: 10), app.debugDescription)
  }

  /// With v2t's mic session off, the keyboard's mic opens v2t, which starts recording in its session (#280): a
  /// keyboard cannot keep recording once the screen locks or its app goes to the background, so it no longer
  /// records by itself unless asked to (V2T_KEYBOARD_RECORDS_ITSELF).
  func testWithNoSessionTheMicOpensV2T() throws {
    continueAfterFailure = false
    XCTAssertTrue(FileManager.default.fileExists(atPath: Self.fixture), "run ios/setup.sh to make \(Self.fixture)")
    allowFullAccess()
    let app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_FIXTURE_AUDIO"] = Self.fixture
    app.launchEnvironment["V2T_KEYBOARD_FIXTURE_AUDIO"] = Self.fixture  // what the keyboard would record by itself
    app.launch()
    downloadModelIfNeeded(app)
    app.terminate()
    app.launch()  // no mic session
    XCTAssertTrue(modelReady(app).waitForExistence(timeout: 120))
    let warm = app.switches["v2t.warm"].firstMatch
    reveal(warm, in: app)
    XCTAssertEqual("\(warm.value ?? "")", "0", "the mic session is on; this test is for the mic key with it off")
    let field = app.textFields["v2t.try"]
    revealAbove(field, in: app)
    sleep(1)
    v2tKeyboard(on: field, in: app)
    sleep(2)  // as long as the keyboard took to ready its own recorder before #280
    app.descendants(matching: .any)["key.mic"].tap()
    let stay = app.buttons["Stop and stay here"]
    XCTAssertTrue(stay.waitForExistence(timeout: 10), "the mic key did not open v2t to record: \(app.debugDescription)")
    XCTAssertTrue(app.staticTexts["Listening"].exists)
    shot("40-no-session-mic-opens-v2t")
    stay.tap()  // the dictation is v2t's: Stop keeps it in History
  }

  /// A dictation in v2t's session carries on through a lock, Notification Centre, Control Centre and leaving the app,
  /// until Done (#280). The keyboard closes and reopens around each; the recording is the app's and never stops.
  /// In the Simulator the clip stands in for the microphone, so this proves v2t's own code keeps the dictation; that
  /// iOS keeps the app's audio session recording while locked is for a phone to show.
  func testSessionDictationCarriesOnThroughLockAndLeaving() throws {
    continueAfterFailure = false
    XCTAssertTrue(FileManager.default.fileExists(atPath: Self.fixture), "run ios/setup.sh to make \(Self.fixture)")
    allowFullAccess()
    let app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_FIXTURE_AUDIO"] = Self.fixture
    app.launch()
    downloadModelIfNeeded(app)
    XCTAssertTrue(modelReady(app).waitForExistence(timeout: 120))
    let warm = app.switches["v2t.warm"].firstMatch
    reveal(warm, in: app)
    func isOn() -> Bool { "\(warm.value ?? "")" == "1" }
    for _ in 0..<3 where !isOn() {
      warm.switches.firstMatch.exists ? warm.switches.firstMatch.tap() : warm.tap()
      let until = Date().addingTimeInterval(3)
      while !isOn(), Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
    }
    XCTAssertTrue(isOn(), "mic-ready switch never turned on")
    sleep(1)
    let field = app.textFields["v2t.try"]
    revealAbove(field, in: app)
    sleep(1)
    v2tKeyboard(on: field, in: app)
    app.descendants(matching: .any)["key.mic"].tap()
    let done = app.buttons["v2t.recording.done"]
    XCTAssertTrue(done.waitForExistence(timeout: 10), app.debugDescription)
    sleep(2)
    shot("41-session-listening")

    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    /// Back in v2t with its keyboard up: the strip is still there, so the dictation is still being recorded.
    func stillListening(after what: String) {
      app.activate()
      if !done.waitForExistence(timeout: 3) {
        revealAbove(field, in: app)
        field.tap()
      }
      XCTAssertTrue(done.waitForExistence(timeout: 10), "the dictation stopped after \(what): \(app.debugDescription)")
    }
    // the screen locks, then is woken and unlocked
    XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
    sleep(4)
    XCUIDevice.shared.press(.home)
    sleep(1)
    XCUIDevice.shared.press(.home)
    stillListening(after: "the lock")
    // Notification Centre, pulled down from the top left, then pushed back up
    let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.001))
    top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.7)))
    sleep(2)
    shot("42-notification-centre")
    springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
      .press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)))
    sleep(1)
    stillListening(after: "Notification Centre")
    // Control Centre, from the top right (where the Simulator has one)
    springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.001))
      .press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.6)))
    sleep(2)
    shot("43-control-centre")
    XCUIDevice.shared.press(.home)
    sleep(1)
    stillListening(after: "Control Centre")
    // leaving for the home screen and coming back
    XCUIDevice.shared.press(.home)
    sleep(3)
    stillListening(after: "leaving the app")
    shot("44-still-listening-after-all")
    // the strip times the whole recording, not the time since the keyboard last reopened
    let status = app.staticTexts["v2t.recording.status"]
    let parts = status.label.split(separator: ":").compactMap { Int($0) }
    let seconds = parts.count == 2 ? parts[0] * 60 + parts[1] : -1
    XCTAssertGreaterThanOrEqual(seconds, 15, "the timer restarted when the keyboard reopened: \(status.label)")
    done.tap()
    let deadline = Date().addingTimeInterval(120)
    while !((field.value as? String) ?? "").lowercased().contains("keyboard"), Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    }
    shot("45-text-after-done")
    XCTAssertTrue(((field.value as? String) ?? "").lowercased().contains("keyboard"), "field: \(field.value ?? "nil")")
  }
}
