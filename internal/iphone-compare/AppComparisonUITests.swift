import XCTest

/// Same app, device, launch fixture and text size in A and B. No permission or download taps.
@MainActor final class AppComparisonUITests: XCTestCase {
  func testPairs() {
    continueAfterFailure = false
    for screen in ["setup", "try", "settings"] {
      for variant in ["A", "B"] {
        let app = XCUIApplication()
        app.launchEnvironment = [
          "V2T_LAYOUT": "en", "V2T_HISTORY": "[]", "V2T_NOTES": "[]",
          "V2T_FIRST_LAUNCH": screen == "setup" ? "1" : "0",
          "V2T_COMPARE_SCREEN": screen, "V2T_COMPARE_VARIANT": variant, "V2T_COMPARE_CAPTURE": "1"
        ]
        if screen == "settings" {
          app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        defer { app.terminate() }
        let current = variant == "A"
        let name = "\(screen)-\(variant)"
        switch screen {
        case "setup":
          let title = app.staticTexts["v2t.onboarding.title"]
          XCTAssertTrue(title.waitForExistence(timeout: 10))
          XCTAssertEqual(title.label, current ? "Add the keyboard" : "Finish adding the keyboard")
          XCTAssertEqual(app.staticTexts["v2t.onboarding.keyboardAdded"].exists, current)
          XCTAssertTrue(app.buttons["Open Settings"].isHittable)
          shot(name)
        case "try":
          XCTAssertTrue(app.buttons["v2t.setUp"].waitForExistence(timeout: 10))
          XCTAssertTrue(app.textFields["v2t.try"].exists)
          XCTAssertEqual(app.buttons["v2t.microphoneOff"].exists, current)
          XCTAssertEqual(app.buttons["v2t.model.download"].exists, current)
          XCTAssertEqual(app.staticTexts["Finish setting up dictation"].exists, !current)
          shot(name)
        default:
          XCTAssertTrue(app.switches["v2t.warm"].firstMatch.waitForExistence(timeout: 10))
          XCTAssertFalse(app.buttons["v2t.permissions.open"].exists)
          shot(name + "-top")
          let footer = app.staticTexts["v2t.version"]
          reveal(footer, in: app)
          XCTAssertTrue(footer.isHittable)
          XCTAssertTrue(app.buttons["v2t.about.open"].firstMatch.exists)
          shot(name + "-bottom")
        }
      }
    }
  }
}
