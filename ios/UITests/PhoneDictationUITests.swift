import AVFoundation
import XCTest

/// The keyboard dictating by itself on a phone (#243, `ios/tools/phone_kb_dictation.sh`): no warm session, the mic
/// key records through the keyboard's own microphone while this runner plays a spoken clip from the phone's speaker,
/// and Done types what the keyboard's own copy of the model heard. The keyboard's debug log keeps each dictation's
/// timings (`local-dictation`: mic key to the first audio, Done to the text, the model's load, memory). Resets nothing
/// on the phone. Skipped unless the runner sets `TEST_RUNNER_V2T_KB_DICTATION_RUN=1`.
@MainActor final class PhoneDictationUITests: XCTestCase {
  let app = XCUIApplication.v2t()
  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)["key.\(id)"] }

  func testKeyboardDictatesByItself() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["V2T_KB_DICTATION_RUN"] == "1", "a phone dictation run only")
    continueAfterFailure = false
    app.launchEnvironment["V2T_TIMING_RUN"] = "1"  // the log goes off after the run only if this run turned it on
    app.launch()
    // no warm session: the keyboard must do it by itself
    let warm = app.switches["v2t.warm"].firstMatch
    reveal(warm, in: app)
    if warm.waitForExistence(timeout: 5), "\(warm.value ?? "")" == "1" {
      warm.switches.firstMatch.exists ? warm.switches.firstMatch.tap() : warm.tap()
      sleep(2)
    }
    XCTAssertEqual("\(warm.value ?? "")", "0", "the mic session is still on")
    // the typing exercise turns the keyboard's debug log on for the run
    let link = app.buttons["settings.typingExercise"]
    reveal(link, in: app)
    XCTAssertTrue(link.waitForExistence(timeout: 10), app.debugDescription)
    link.tap()
    XCTAssertTrue(app.staticTexts["v2t.exercise.sentence"].waitForExistence(timeout: 10))
    app.navigationBars.buttons.firstMatch.tap()

    let clip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "keyboard-dictation", withExtension: "wav"))
    try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
    try AVAudioSession.sharedInstance().setActive(true)
    let player = try AVAudioPlayer(contentsOf: clip)
    player.volume = 1

    var texts: [String] = []
    for round in 1...4 {
      if round == 4 { app.terminate(); app.launch() }  // a later open, after the host app restarted
      let field = app.textFields["v2t.try"]
      revealAbove(field, in: app)
      field.tap()
      for _ in 0..<5 where !key("letters-q").waitForExistence(timeout: 3) {
        if app.buttons["Next keyboard"].exists { app.buttons["Next keyboard"].tap() }
      }
      XCTAssertTrue(key("letters-q").waitForExistence(timeout: 10), "the v2t keyboard did not come up")
      if round == 1 { sleep(45) }  // the first open after an install prepares the model for this keyboard (31 s measured)
      let before = (field.value as? String) ?? ""
      key("mic").tap()
      let done = app.buttons["v2t.recording.done"]
      XCTAssertTrue(done.waitForExistence(timeout: 10), "no recording strip in round \(round)")
      XCTAssertFalse(app.buttons["Stop and stay here"].exists, "the mic key opened v2t")
      player.currentTime = 0
      player.play()
      while player.isPlaying { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
      sleep(1)
      shot("phone-kb-dictation-\(round)")
      done.tap()
      let deadline = Date().addingTimeInterval(60)
      while ((field.value as? String) ?? "") == before, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
      let after = (field.value as? String) ?? ""
      texts.append(String(after.dropFirst(before.count)))
      sleep(2)
    }
    for (i, t) in texts.enumerated() { print("PHONE KB DICTATION \(i + 1): \(t)") }
    XCTAssertTrue(texts.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty }, "a dictation typed nothing: \(texts)")
    sleep(2)  // the keyboard writes its log within a second
  }
}
