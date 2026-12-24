import XCTest

extension XCTestCase {
  /// The home screen's Set up opens onboarding's keyboard step, whose Open Settings leads to Keyboards › v2t › Allow
  /// Full Access, as a user would. On the iOS 27.1 Simulator the link opens Settings' top level rather than v2t's own page, so
  /// both routes are handled. `on: false` turns it off again.
  @MainActor func allowFullAccess(_ on: Bool = true) {
    let app = XCUIApplication.v2t()
    app.launch()
    let setUp = app.buttons["v2t.setUp"]
    if setUp.waitForExistence(timeout: 5) {
      setUp.tap()
      let open = app.buttons["v2t.onboarding.next"]
      XCTAssertTrue(open.waitForExistence(timeout: 5) && open.label == "Open Settings", app.debugDescription)
      open.tap()
    } else {
      // the keyboard has opened with Full Access before: Advanced keeps the permissions and Open Settings
      openAdvanced(app)
      let open = app.buttons["v2t.permissions.settings"]
      reveal(open, in: app)
      open.tap()
    }
    let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 30))  // Settings opens slowly on a busy Mac
    let route = settings.staticTexts["Keyboards"].firstMatch.waitForExistence(timeout: 10) ? ["Keyboards"] : ["General", "Keyboard", "Keyboards", "v2t"]
    for label in route {
      let row = settings.staticTexts[label].firstMatch
      for _ in 0..<6 where !row.waitForExistence(timeout: 1) { settings.swipeUp(velocity: .slow) }  // rows load as they scroll in
      // a fresh Simulator has not added the keyboard yet: add it as a user would, from Add New Keyboard
      let add = settings.descendants(matching: .any)["AddNewKeyboard"].firstMatch
      if label == "v2t", !row.exists, add.exists {
        add.tap()
        let thirdParty = settings.cells.containing(.staticText, identifier: "v2t").firstMatch
        for _ in 0..<6 where !thirdParty.waitForExistence(timeout: 2) { settings.swipeUp(velocity: .slow) }
        thirdParty.tap()
        sleep(2)
      }
      XCTAssertTrue(row.waitForExistence(timeout: 10), "no \(label) in Settings")
      let cell = settings.cells.containing(.staticText, identifier: label).firstMatch
      (cell.exists ? cell : row).tap()
      sleep(1)
    }
    let added = settings.switches["v2t"].firstMatch
    if added.waitForExistence(timeout: 5), (added.value as? String) != "1" { added.switches.firstMatch.exists ? added.switches.firstMatch.tap() : added.tap() }
    let toggle = settings.switches["Allow Full Access"].firstMatch
    XCTAssertTrue(toggle.waitForExistence(timeout: 10))
    if ((toggle.value as? String) == "1") != on {
      toggle.switches.firstMatch.exists ? toggle.switches.firstMatch.tap() : toggle.tap()
      let allow = settings.alerts.buttons["Allow"].firstMatch
      if on, allow.waitForExistence(timeout: 5) { allow.tap() }
    }
    if on { shot("10-full-access") }
    settings.terminate()
  }
}
