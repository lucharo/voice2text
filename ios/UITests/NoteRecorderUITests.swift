import XCTest

/// Recording a note (#363) with a synthetic clip standing in for the microphone (V2T_FIXTURE_AUDIO): the recording screen
/// over the whole app, Stop and save ending on the list with the note in it, and Cancel keeping nothing.
@MainActor final class NoteRecorderUITests: XCTestCase {
  let app = XCUIApplication.v2t()
  private var stop: XCUIElement { app.buttons["v2t.recorder.stop"] }

  /// Two notes as v2t keeps them and one from before it kept the sound.
  private var seed: String {
    let now = Date().timeIntervalSinceReferenceDate
    func sound(_ length: Double, _ turn: Double) -> String {
      let levels = (0..<48).map { bar in
        let word = abs(sin(Double(bar) * 0.55 + turn)), phrase = 0.35 + 0.65 * abs(sin(Double(bar) * 0.13 + turn))
        return String(Int(90 * word * phrase) + 4)
      }
      return #"{"length":\#(length),"levels":[\#(levels.joined(separator: ","))]}"#
    }
    func note(_ ago: Double, _ text: String, _ rest: String = "") -> String {
      #"{"id":"\#(UUID().uuidString)","date":\#(now - ago),"text":"\#(text)"\#(rest)}"#
    }
    return "[" + [
      note(86_400, "Pick up a new bike light and bring the old mount to check the fit.", #","sound":\#(sound(17, 1))"#),
      note(100_000, "Ideas for the talk. Open with the map, then the two photos. Keep the numbers for the end and leave five minutes for questions.",
           #","sound":\#(sound(64, 2.2))"#),
      note(180_000, "Try the park route on Saturday. Bring a flask if it's cold."),
    ].joined(separator: ",") + "]"
  }

  func testUnreadableNotesAreNotShownAsEmpty() throws {
    let dir = try testFiles(for: app)
    let file = dir.appending(path: "notes.json")
    try Data(seed.utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
    app.launch()
    openTab(app, "Notes")
    XCTAssertTrue(app.staticTexts["Couldn't open your notes."].waitForExistence(timeout: 5))
    shot("notes-read")
    XCTAssertFalse(app.staticTexts["No notes yet"].exists)
  }

  private func record() {
    continueAfterFailure = false
    XCTAssertTrue(FileManager.default.fileExists(atPath: DictationUITests.fixture), "run ios/setup.sh to make the clip")
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    app.launchEnvironment["V2T_FIXTURE_AUDIO"] = DictationUITests.fixture
    app.launchEnvironment["V2T_NOTES"] = seed
    app.launch()
    downloadModelIfNeeded(app)
    _ = modelReady(app)
    app.tabBars.buttons["Notes"].tap()
    app.buttons["Record a note"].tap()
    allowMicrophone()
    XCTAssertTrue(stop.waitForExistence(timeout: 10), app.debugDescription)
  }

  /// A Simulator v2t has not recorded on yet asks for the microphone first.
  private func allowMicrophone() {
    let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"].firstMatch
    if !stop.waitForExistence(timeout: 3), allow.exists { allow.tap() }
  }

  func testANoteRecordsOnTheWholeScreenAndLandsInTheList() {
    record()
    XCTAssertFalse(app.tabBars.buttons["Try"].isHittable)
    sleep(8)
    shot("note-recording")
    stop.tap()
    shot("note-saving")
    let landed = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'keyboard'")).firstMatch
    XCTAssertTrue(landed.waitForExistence(timeout: 60), app.debugDescription)
    XCTAssertTrue(stop.waitForNonExistence(timeout: 5))
    XCTAssertTrue(app.buttons["Record a note"].isEnabled)
    XCTAssertFalse(app.staticTexts["Note saved."].exists)
    sleep(1)
    shot("note-list")
  }

  func testCancelAsksAndKeepsNothing() {
    record()
    app.buttons["v2t.recorder.cancel"].tap()
    XCTAssertTrue(app.buttons["Delete recording"].waitForExistence(timeout: 5))
    sleep(1)
    shot("note-cancel")
    app.buttons["Delete recording"].tap()
    XCTAssertTrue(stop.waitForNonExistence(timeout: 5))
    XCTAssertTrue(app.buttons["Record a note"].isEnabled)
    XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'keyboard'")).firstMatch.exists)
  }
}
