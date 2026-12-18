import XCTest

/// Sending saved notes to a link (#364): off at first, https only, set up by a setup link, and what a note says about its sending. The
/// parts that need an address to answer run against tools/note_server.py (V2T_NOTE_SERVER, "https://localhost:8443"),
/// whose certificate the Simulator must trust; without it they are skipped.
@MainActor final class NoteWebhookUITests: XCTestCase {
  let app = XCUIApplication.v2t()
  private let id = UUID().uuidString  // the server remembers the notes it has had
  private var status: XCUIElement { app.descendants(matching: .any)["v2t.note.sending"].firstMatch }

  private func launch(keepNotes: Bool = false) {
    continueAfterFailure = false
    let seed = #"[{"id":"\#(id)","date":\#(Date().timeIntervalSinceReferenceDate),"text":"Ask Sam about the train on Friday."}]"#
    app.launchEnvironment["V2T_NOTES"] = keepNotes ? nil : seed
    app.launch()
  }

  private func server() throws -> String {
    let server = ProcessInfo.processInfo.environment["V2T_NOTE_SERVER"] ?? ""
    try XCTSkipIf(server.isEmpty, "no address to answer (V2T_NOTE_SERVER)")
    return server
  }

  /// Settings › Notes, with Send notes in view under the Action button's steps.
  private func openPage() {
    openSettingsPage(app, "v2t.notes.open", title: "Notes")
    reveal(app.switches["v2t.webhook.on"].firstMatch, in: app)
  }

  private func turnOn() {
    app.switches["v2t.webhook.on"].firstMatch.switches.firstMatch.tap()
    XCTAssertTrue(app.textFields["v2t.webhook.address"].waitForExistence(timeout: 5))
  }

  private func type(address: String) {
    let field = app.textFields["v2t.webhook.address"]
    field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()  // the cursor after the old address
    if let old = field.value as? String, old.hasPrefix("http"), old != field.placeholderValue {
      field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
    }
    field.typeText(address + "\n")
  }

  private func openNote() {
    app.tabBars.buttons["Notes"].tap()
    if app.navigationBars["Note"].waitForExistence(timeout: 1) { return }
    let note = app.staticTexts["Ask Sam about the train on Friday."].firstMatch
    XCTAssertTrue(note.waitForExistence(timeout: 5))
    note.tap()
    if !app.navigationBars["Note"].waitForExistence(timeout: 3) { note.tap() }  // a tap while the tab changes is lost
  }

  private func waitForStatus(_ text: String, timeout: TimeInterval = 15) {
    XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.waitForExistence(timeout: timeout), text)
  }

  func testItIsOffUntilTurnedOnAndTakesOnlyHttps() {
    launch()
    openNote()
    XCTAssertFalse(app.buttons["v2t.note.send"].exists)
    openPage()
    XCTAssertFalse(app.textFields["v2t.webhook.address"].exists)
    shot("webhook-off")
    turnOn()
    // with no link, the page says where one comes from: a prompt for the computer's agent, or the guide
    let field = app.textFields["v2t.webhook.address"]
    if let old = field.value as? String, old.hasPrefix("http"), old != field.placeholderValue {
      field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
      field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
    }
    let copy = app.descendants(matching: .any)["v2t.webhook.copyPrompt"].firstMatch
    let guide = app.descendants(matching: .any)["v2t.webhook.guide"].firstMatch
    reveal(guide, in: app)  // below the Action button's steps
    XCTAssertTrue(copy.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertTrue(guide.exists)
    shot("webhook-get-a-link")
    copy.tap()
    XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Copied")).firstMatch.waitForExistence(timeout: 3))
    revealAbove(field, in: app)
    type(address: "http://example.com")
    XCTAssertFalse(copy.exists, "the link's help stays once a link is typed")
    waitForStatus("starts with https")
    shot("webhook-not-https")
    type(address: "https://example.com/notes")
    XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "starts with https")).firstMatch.exists)
  }

  /// A server's setup link fills the link in, after asking, and checks it at once.
  func testASetupLinkAsksThenChecks() throws {
    let server = ProcessInfo.processInfo.environment["V2T_NOTE_SERVER"] ?? ""
    let link = server.isEmpty ? "https://example.com/notes" : server + "/notes"
    launch()
    var setup = try XCTUnwrap(URLComponents(string: "v2t://send-notes"))
    setup.queryItems = [URLQueryItem(name: "link", value: link)]
    app.open(try XCTUnwrap(setup.url))
    let send = app.alerts.buttons["Send notes"]
    XCTAssertTrue(send.waitForExistence(timeout: 10))
    shot("webhook-setup-link")
    send.tap()
    XCTAssertTrue(app.textFields["v2t.webhook.address"].waitForExistence(timeout: 5))
    XCTAssertEqual(app.textFields["v2t.webhook.address"].value as? String, link)
    if !server.isEmpty { waitForStatus("Connected") }
    shot("webhook-setup-checked")
  }

  /// A setup link opened while Send notes is open replaces the link there, and leaving that page keeps it.
  func testASetupLinkWinsOverAnOpenEditor() throws {
    launch()
    openPage()
    turnOn()
    type(address: "https://old.example/notes")
    var setup = try XCTUnwrap(URLComponents(string: "v2t://send-notes"))
    setup.queryItems = [URLQueryItem(name: "link", value: "https://new.example/notes")]
    // as a scanned code does; app.open would start v2t again and lose the open page
    XCUIDevice.shared.system.open(try XCTUnwrap(setup.url))
    let open = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
    if open.waitForExistence(timeout: 3) { open.tap() }
    let send = app.alerts.buttons["Send notes"]
    XCTAssertTrue(send.waitForExistence(timeout: 10))
    send.tap()
    app.buttons["Done"].firstMatch.tap()
    XCTAssertTrue(app.navigationBars["Notes"].waitForExistence(timeout: 5), "the page under the sheet is still open")
    XCTAssertEqual(app.textFields["v2t.webhook.address"].firstMatch.value as? String, "https://new.example/notes")
    app.navigationBars.buttons.element(boundBy: 0).tap()  // leave the page that showed the old link
    openPage()
    XCTAssertEqual(app.textFields["v2t.webhook.address"].value as? String, "https://new.example/notes")
  }

  func testATestAndANoteArrive() throws {
    let server = try server()
    launch()
    openPage()
    turnOn()
    type(address: server + "/moved")
    waitForStatus("redirects")
    type(address: server + "/notes")
    waitForStatus("Connected")
    shot("webhook-test-arrived")

    openNote()
    waitForStatus("Not sent")
    app.buttons["v2t.note.send"].tap()
    waitForStatus("Sent")
    shot("webhook-note-sent")
  }

  func testAFailedNoteSaysWhyAndGoesOnTryNow() throws {
    let server = try server()
    launch()
    openPage()
    turnOn()
    type(address: server + "/once-503")
    openNote()
    app.buttons["v2t.note.send"].tap()
    waitForStatus("answered 503")
    shot("webhook-note-waiting")
    app.buttons["v2t.note.send"].tap()
    waitForStatus("Sent")
  }

  /// Only a redirect that carries the note on counts; the other kind ends on a page that answers 200 without it.
  func testARedirectThatDropsTheNoteIsNoDelivery() throws {
    let server = try server()
    launch()
    openPage()
    turnOn()
    type(address: server + "/moved")
    openNote()
    app.buttons["v2t.note.send"].tap()
    waitForStatus("redirects")
    openPage()
    type(address: server + "/moved-with-note")
    waitForStatus("Connected")
    openNote()
    waitForStatus("Sent")
  }

  /// The upload is iOS's, so it goes on when v2t is gone, and iOS wakes v2t to hear how it went. /slow refuses a note
  /// it already has, so one sent twice would still be waiting.
  func testANoteGoesWithTheAppClosed() throws {
    let server = try server()
    launch()
    openPage()
    turnOn()
    type(address: server + "/slow")
    openNote()
    app.buttons["v2t.note.send"].tap()
    waitForStatus("Waiting to send")
    app.terminate()
    sleep(12)  // /slow answers after 8 s
    launch(keepNotes: true)
    openNote()
    waitForStatus("Sent")
  }
}
