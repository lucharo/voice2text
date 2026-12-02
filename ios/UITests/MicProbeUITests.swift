import XCTest

/// #243 feasibility probe: opens the v2t keyboard once with the mic probe asked for, then reads what it found.
/// Skipped unless the runner sets TEST_RUNNER_V2T_MIC_PROBE=1.
@MainActor final class MicProbeUITests: XCTestCase {
  func testKeyboardOpensTheMicrophone() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["V2T_MIC_PROBE"] == "1", "a mic probe run only")
    var app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_MIC_PROBE"] = "1"
    app.launch()
    let field = app.textFields["v2t.try"]
    reveal(field, in: app)
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tap()
    let q = app.descendants(matching: .any)["key.letters-q"]
    for _ in 0..<5 where !q.waitForExistence(timeout: 3) {
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() }
    }
    XCTAssertTrue(q.waitForExistence(timeout: 10), "the v2t keyboard did not come up")
    // a microphone prompt for the keyboard, if iOS shows one
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    let allow = springboard.buttons["Allow"]
    if allow.waitForExistence(timeout: 3) { allow.tap() }
    sleep(100)  // MicProbe 1.5 s, WebMicProbe from 2.5 s for up to 8 s, then SpeechProbe from 12 s (a model load may take a minute)
    shot("mic-probe")
    app.terminate()
    app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_MIC_PROBE_READ"] = "1"
    app.launch()
    let result = app.staticTexts["v2t.micprobe"]
    reveal(result, in: app)
    XCTAssertTrue(result.waitForExistence(timeout: 10))
    print("MIC PROBE RESULT: \(result.label)")
  }
}
