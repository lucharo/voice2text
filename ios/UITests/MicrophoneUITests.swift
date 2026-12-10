import XCTest

/// The app names the microphone beside the mic switch, and its choice is under Advanced. The full iPad panel
/// also names the input. The synthetic clip makes the reported name independent of the Mac's own input.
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
    openTab(app, "Settings")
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
    let mic = app.staticTexts["v2t.recording.mic"]
    if UIDevice.current.userInterfaceIdiom == .pad {
      XCTAssertTrue(mic.waitForExistence(timeout: 10), app.debugDescription)
      XCTAssertEqual(mic.label, "Microphone: Test clip")
    } else {
      XCTAssertFalse(mic.exists, "the compact recording strip leaves out the microphone name")
    }
    // no microphone change mid-dictation (MicrophoneChoiceTests): the picker is under Advanced, out of reach of a
    // dictation typed on the home screen
    // V2T_HOLD_SECONDS keeps the waveform up longer, for a screen recording of it
    let hold = Double(ProcessInfo.processInfo.environment["V2T_HOLD_SECONDS"] ?? "") ?? 2
    RunLoop.current.run(until: Date().addingTimeInterval(hold))
    shot("21-keyboard-microphone")
    cancel.tap()
    XCTAssertTrue(letter.waitForExistence(timeout: 10))
    XCTAssertTrue(letter.isHittable)
    XCTAssertEqual(letter.frame.minY, typingY, accuracy: 1, "Cancel did not restore the typing keyboard's height")
  }
}
