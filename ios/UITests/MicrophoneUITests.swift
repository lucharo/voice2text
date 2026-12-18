import XCTest

/// The app names the microphone beside the mic switch, and its choice is under Advanced. The recording panel, the
/// iPhone's strip included (#282), also names the input. The synthetic clip makes the reported name independent of
/// the Mac's own input.
@MainActor final class MicrophoneUITests: XCTestCase {
  func testTheAppNamesTheMicrophoneAndTheKeyboardRecords() throws {
    continueAfterFailure = false
    XCTAssertTrue(FileManager.default.fileExists(atPath: DictationUITests.fixture), "run ios/setup.sh to make \(DictationUITests.fixture)")
    let app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_FIXTURE_AUDIO"] = DictationUITests.fixture
    app.launch()
    // Full Access is set once per Simulator; the setup list says so once the keyboard has opened with it
    if !keyboardIsOn(app, timeout: 5) {
      app.terminate()
      allowFullAccess()
      app.launch()
    }
    downloadModelIfNeeded(app)  // without the model the mic opens the download screen instead of recording
    openDictation(app)
    let warm = app.switches["v2t.warm"].firstMatch
    reveal(warm, in: app)
    XCTAssertTrue(warm.waitForExistence(timeout: 10))
    func isOn() -> Bool { "\(warm.value ?? "")" == "1" }
    for _ in 0..<3 where !isOn() {
      warm.switches.firstMatch.exists ? warm.switches.firstMatch.tap() : warm.tap()
      let until = Date().addingTimeInterval(3)
      while !isOn(), Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
    }
    XCTAssertTrue(isOn(), "mic-ready switch never turned on")
    // the app names the input beside the switch
    XCTAssertTrue(app.staticTexts["Recording from Test clip"].waitForExistence(timeout: 5), app.debugDescription)
    // the microphone choice is under Advanced, on this iPhone's microphone unless changed
    openAdvanced(app)
    let choice = app.descendants(matching: .any)["v2t.microphoneChoice"].firstMatch
    reveal(choice, in: app)
    XCTAssertTrue(choice.waitForExistence(timeout: 5), app.debugDescription)
    shot("20-app-microphone")
    backHome(app)

    openTab(app, "Try")

    let field = app.textFields["v2t.try"]
    revealAbove(field, in: app)  // clear of the navigation bar: under it the field reads hittable but the tap misses
    sleep(1)
    let key = { (id: String) in app.descendants(matching: .any)["key.\(id)"] }
    for _ in 0..<2 where !key("letters-q").exists {
      field.tap()
      // the keyboard extension can take seconds to load on a busy Mac; switching again too soon skips past it
      for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 10) {
        if app.buttons["Next keyboard"].exists { app.buttons["Next keyboard"].tap() }
      }
    }
    XCTAssertTrue(key("mic").waitForExistence(timeout: 10), app.debugDescription)
    let letter = key("letters-q")
    XCTAssertTrue(letter.isHittable)
    let typingY = letter.frame.minY
    key("mic").tap()

    let cancel = app.buttons["v2t.recording.cancel"]
    XCTAssertTrue(cancel.waitForExistence(timeout: 10), app.debugDescription)
    // the iPhone's strip names the microphone too, under the timer (#282), as a button that opens the picker (#248)
    let mic = app.buttons["v2t.recording.mic"]
    XCTAssertTrue(mic.waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertEqual(mic.label, "Microphone: Test clip")
    // V2T_HOLD_SECONDS keeps the waveform up longer, for a screen recording of it
    let hold = Double(ProcessInfo.processInfo.environment["V2T_HOLD_SECONDS"] ?? "") ?? 2
    RunLoop.current.run(until: Date().addingTimeInterval(hold))
    shot("21-keyboard-microphone")

    // Switch microphone LIVE while recording (#248): tap the mic button, verify the picker opens, pick Connected headset
    mic.tap()
    let connected = app.buttons["v2t.micPicker.connected"]
    let iphone = app.buttons["v2t.micPicker.iphone"]
    XCTAssertTrue(connected.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(iphone.isSelected, "expected This iPhone to be selected initially")
    XCTAssertFalse(connected.isSelected)
    shot("22-keyboard-mic-picker-recording")
    connected.tap()
    // Picker closes, recording continues uninterrupted, and the active mic updates live to Test headset
    XCTAssertTrue(connected.waitForNonExistence(timeout: 5))
    XCTAssertTrue(cancel.exists && cancel.isHittable)
    let switched = NSPredicate(format: "label == 'Microphone: Test headset'")
    expectation(for: switched, evaluatedWith: mic)
    waitForExpectations(timeout: 5)
    shot("23-keyboard-mic-switched-live")

    cancel.tap()
    XCTAssertTrue(letter.waitForExistence(timeout: 10))
    XCTAssertTrue(letter.isHittable)
    XCTAssertEqual(letter.frame.minY, typingY, accuracy: 1, "Cancel did not restore the typing keyboard's height")

    // Choose microphone from the keyboard while NOT recording (dictation drawer opened from the suggestion bar clock)
    let clock = app.buttons["v2t.history.open"]
    XCTAssertTrue(clock.waitForExistence(timeout: 5), app.debugDescription)
    clock.tap()
    XCTAssertTrue(iphone.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(connected.isSelected, "choice made while recording should persist in the keyboard drawer")
    shot("24-keyboard-mic-picker-drawer")
    iphone.tap()
    XCTAssertTrue(iphone.isSelected)
    app.buttons["v2t.history.close"].tap()
    XCTAssertTrue(letter.waitForExistence(timeout: 5))

    // Start recording again and confirm it begins on the choice picked from the keyboard ("Test clip")
    key("mic").tap()
    XCTAssertTrue(mic.waitForExistence(timeout: 10), app.debugDescription)
    let restored = NSPredicate(format: "label == 'Microphone: Test clip'")
    expectation(for: restored, evaluatedWith: mic)
    waitForExpectations(timeout: 5)
    cancel.tap()
    XCTAssertTrue(letter.waitForExistence(timeout: 10))
  }

  /// Exercises the keyboard microphone picker across all three keyboard surfaces (dictation drawer, recording strip
  /// and ready strip) and captures 2x Simulator screenshots without requiring a 627 MB speech model download (#248).
  func testKeyboardMicPickerInDrawerRecordingAndReadyStrip() {
    continueAfterFailure = false
    let app = XCUIApplication.v2t()
    func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    func openKeyboard(preview: String?) {
      app.launchEnvironment["V2T_LAYOUT"] = "en"
      app.launchEnvironment["V2T_HISTORY"] = KeyboardHistoryUITests.seed()
      app.launchEnvironment["V2T_SEED_RECENT"] = "1"
      if let preview {
        app.launchEnvironment["V2T_PREVIEW_RECORDING"] = preview
      } else {
        app.launchEnvironment.removeValue(forKey: "V2T_PREVIEW_RECORDING")
      }
      app.launch()
      if !keyboardIsOn(app, timeout: 5) {
        app.terminate()
        allowFullAccess()
        app.launch()
      }
      openTab(app, "Try")
      let field = app.textFields["v2t.try"]
      XCTAssertTrue(field.waitForExistence(timeout: 10), app.debugDescription)
      field.tap()
      let target = preview == nil ? any("key.letters-q")
        : any(preview == "ready" ? "v2t.history.dictate" : "v2t.recording.cancel")
      for _ in 0..<8 where !target.waitForExistence(timeout: 6) {
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); continue }
        let globe = app.buttons["Next keyboard"].firstMatch
        if globe.exists, globe.isHittable { globe.tap() } else { field.tap() }
      }
      XCTAssertTrue(target.waitForExistence(timeout: 10), app.debugDescription)
    }

    // 1. Typing keyboard -> dictation drawer -> pick Connected headset
    openKeyboard(preview: nil)
    let clock = app.buttons["v2t.history.open"]
    XCTAssertTrue(clock.waitForExistence(timeout: 5), app.debugDescription)
    clock.tap()
    let iphone = app.buttons["v2t.micPicker.iphone"]
    let connected = app.buttons["v2t.micPicker.connected"]
    XCTAssertTrue(iphone.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(connected.exists)
    connected.tap()
    XCTAssertTrue(connected.isSelected)
    shot("24-keyboard-mic-picker-drawer")
    app.terminate()

    // 2. Recording strip -> opens with Connected headset -> open inline picker -> switch live to This iPhone
    openKeyboard(preview: "listening")
    sleep(1)  // let the preview waveform draw
    let recMic = app.buttons["v2t.recording.mic"]
    XCTAssertTrue(recMic.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertEqual(recMic.label, "Microphone: Connected headset")
    recMic.tap()
    XCTAssertTrue(iphone.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(connected.isSelected)
    shot("22-keyboard-mic-picker-recording")
    iphone.tap()
    XCTAssertTrue(iphone.waitForNonExistence(timeout: 5))
    XCTAssertEqual(recMic.label, "Microphone: iPhone Microphone")
    app.terminate()

    // 3. Ready strip -> open inline picker -> verify toggle and restore default (This iPhone)
    openKeyboard(preview: "ready")
    let readyMic = app.buttons["v2t.history.mic"]
    XCTAssertTrue(readyMic.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertEqual(readyMic.label, "Microphone: This iPhone")
    readyMic.tap()
    XCTAssertTrue(connected.waitForExistence(timeout: 5), app.debugDescription)
    shot("23-keyboard-mic-picker-ready")
    connected.tap()
    XCTAssertTrue(connected.waitForNonExistence(timeout: 5))
    XCTAssertEqual(readyMic.label, "Microphone: Connected headset")
    // Restore default choice so subsequent tests start on This iPhone
    readyMic.tap()
    XCTAssertTrue(iphone.waitForExistence(timeout: 5), app.debugDescription)
    iphone.tap()
    XCTAssertEqual(readyMic.label, "Microphone: This iPhone")
    app.terminate()
  }
}
