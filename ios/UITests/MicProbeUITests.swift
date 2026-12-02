import XCTest

/// #243 feasibility probe: opens the v2t keyboard four times (the second in the same process as the first, the
/// third and fourth each in a new one) and reads how long the speech model took to load each time.
/// Skipped unless the runner sets TEST_RUNNER_V2T_LOAD_PROBE=1.
@MainActor final class MicProbeUITests: XCTestCase {
  func testModelLoadOnLaterOpens() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["V2T_LOAD_PROBE"] == "1", "a load probe run only")
    var app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_LOAD_PROBE"] = "1"
    for (open, wait) in [(1, 60), (2, 15), (3, 40), (4, 40)] as [(Int, UInt32)] {
      if open > 1 { app = XCUIApplication.v2t() }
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
      XCTAssertTrue(q.waitForExistence(timeout: 10), "the v2t keyboard did not come up for open \(open)")
      sleep(wait)
      shot("load-probe-\(open)")
      app.terminate()  // the keyboard closes; after opens 2 and 3 its process ends
      sleep(3)
    }
    app = XCUIApplication.v2t()
    app.launchEnvironment["V2T_MIC_PROBE_READ"] = "1"
    app.launch()
    let result = app.staticTexts["v2t.micprobe"]
    reveal(result, in: app)
    XCTAssertTrue(result.waitForExistence(timeout: 10))
    print("LOAD PROBE RESULT: \(result.label)")
  }
}
