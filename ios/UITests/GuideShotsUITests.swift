import XCTest

/// The screens the iPhone guide (docs/public/iphone.md) shows that no other test reaches: the app's handoff screen after
/// the keyboard's mic opened it, and the card saying which model this device gets. A synthetic clip
/// (V2T_FIXTURE_AUDIO) stands in for the microphone, so nothing records the room.
@MainActor final class GuideShotsUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  /// What the keyboard's mic does with no microphone session: it opens v2t://dictate, the app starts recording and
  /// asks you to go back to your app.
  func testKeyboardLaunchShowsTheHandoffScreen() {
    openHandoff()
    XCTAssertTrue(app.buttons["Stop and stay here"].exists)
    shot("30-keyboard-handoff")
    stopHandoff()
    endMicSession()
  }

  /// At the largest text size the screen is taller than the phone: it opens at its top, and scrolls to its button.
  func testTheHandoffScreenScrollsAtTheLargestText() {
    let usual = app.launchArguments
    app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
    openHandoff()
    XCTAssertTrue(app.staticTexts["Listening"].isHittable)
    XCTAssertFalse(app.buttons["Stop and stay here"].isHittable, "fits without scrolling: this test shows nothing")
    shot("30b-keyboard-handoff-largest-text")
    reveal(app.buttons["Stop and stay here"], in: app)
    shot("30c-keyboard-handoff-largest-text-end")
    stopHandoff()
    app.launchArguments = usual
    app.launch()
    endMicSession()
  }

  private func openHandoff() {
    continueAfterFailure = false
    XCTAssertTrue(FileManager.default.fileExists(atPath: DictationUITests.fixture), "run ios/setup.sh to make \(DictationUITests.fixture)")
    app.launchEnvironment["V2T_FIXTURE_AUDIO"] = DictationUITests.fixture
    app.launch()
    downloadModelIfNeeded(app)  // without the model the keyboard's mic opens the download screen instead (#124)
    app.openFromTheKeyboard()
    XCTAssertTrue(app.staticTexts["Listening"].waitForExistence(timeout: 10), app.debugDescription)
  }

  private func stopHandoff() {
    app.buttons["Stop and stay here"].tap()
    XCTAssertTrue(app.staticTexts["Listening"].waitForNonExistence(timeout: 5))
  }

  /// Leaves no microphone session on for the next test.
  private func endMicSession() {
    openSettings(app)
    let warm = app.switches["v2t.warm"].firstMatch
    revealAbove(warm, in: app)
    if "\(warm.value ?? "")" == "1" { warm.switches.firstMatch.tap() }
  }

  /// When the microphone cannot start, the screen the keyboard's mic opens says why, rather than that the keyboard
  /// records in place.
  func testHandoffSaysWhyTheMicrophoneDidNotStart() {
    continueAfterFailure = false
    app.launchEnvironment["V2T_FIXTURE_AUDIO"] = DictationUITests.fixture
    for (failure, title) in [("1", "The microphone didn't start"), ("denied", "The microphone is off")] {
      app.launchEnvironment["V2T_FIXTURE_MIC_FAILS"] = failure
      app.launch()
      downloadModelIfNeeded(app)  // without the model the mic opens the download screen before trying the microphone
      app.openFromTheKeyboard()
      XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 10), app.debugDescription)
      XCTAssertFalse(app.staticTexts["Mic is ready"].exists || app.staticTexts["Listening"].exists)
      shot("32-handoff-microphone-\(failure)")
      app.buttons["Close"].tap()
      XCTAssertTrue(app.navigationBars["v2t"].waitForExistence(timeout: 5), app.debugDescription)
      XCTAssertEqual(app.buttons["v2t.microphoneOff"].exists, failure == "denied")
      shot("33-try-microphone-\(failure)")
      app.terminate()
    }
  }

  /// Before the model is on the device, Try offers a download row on iPhone and a compact button on iPad.
  func testSetupRowOffersTheDownload() throws {
    continueAfterFailure = false
    app.launch()
    let download = app.buttons["v2t.model.download"]
    guard download.waitForExistence(timeout: 20) else { throw XCTSkip("the speech model is on this Simulator") }
    XCTAssertTrue(download.isHittable)
    if UIDevice.current.userInterfaceIdiom == .phone {
      XCTAssertTrue(download.label.contains("Download speech"))
      XCTAssertTrue(download.label.contains("MB"))
      XCTAssertGreaterThan(download.frame.width, app.frame.width / 2)
    } else {
      XCTAssertLessThan(download.frame.height, 44, "the Download button wrapped onto two lines")
    }
    shot("40-setup-download")
  }

  /// The speech models under Settings › Advanced, for the guide.
  func testAdvancedShowsTheSpeechModel() {
    continueAfterFailure = false
    app.launch()
    openAdvanced(app)
    let how = app.descendants(matching: .any)["v2t.model.evaluation"].firstMatch
    reveal(how, in: app)
    XCTAssertTrue(how.waitForExistence(timeout: 5), app.debugDescription)
    shot("31-speech-model")
  }
}
