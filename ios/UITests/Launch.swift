import XCTest

extension XCUIApplication {
  /// The v2t app with About v2t already seen, so a test starts on the setup list even on a fresh Simulator, where
  /// the first launch would open About v2t over it. AboutUITests sets V2T_FIRST_LAUNCH itself.
  static func v2t() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchEnvironment["V2T_FIRST_LAUNCH"] = "0"
    app.launchEnvironment["V2T_KEYBOARD_RECORDS_ITSELF"] = "0"
    app.launchEnvironment["V2T_DICTATE_WITH"] = "micKey"  // a key to tap, where the app's own default is holding space
    app.launchEnvironment["V2T_KEYBOARD_OPENS_ON_LETTERS"] = "1"
    app.launchEnvironment["V2T_KEYBOARD_REQUEST"] = keyboardRequest
    return app
  }

  static let keyboardRequest = "ui-test"

  /// Opens v2t as the keyboard's mic does when no session is on.
  func openFromTheKeyboard() {
    open(URL(string: "v2t://dictate?request=\(Self.keyboardRequest)")!)
  }
}

extension XCTestCase {
  /// A separate folder so the test can deny and restore writes while the app is open.
  @MainActor func testFiles(for app: XCUIApplication) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock {
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
      try FileManager.default.removeItem(at: dir)
    }
    app.launchEnvironment["V2T_TEST_FILES"] = dir.path
    app.launchEnvironment["V2T_LAYOUT"] = "en"  // no iCloud
    return dir
  }
}
