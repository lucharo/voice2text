import Testing
import UIKit
@testable import V2TKeyboardCore

/// A finger that lands on return, shift, 123 or the mic and slides: what the key area does with it, page changes
/// included, as Apple's keyboard on iOS 27.2 does.
@MainActor final class KeySlideTests: KeyboardViewDelegate {
  typealias Finger = KeyboardFeelTests.Finger

  /// What the keys did, in order: the text typed and the actions.
  var did: [String] = [], history = 0
  func keyboardView(_ v: KeyboardView, typed text: String, at point: CGPoint?, landed: TimeInterval?) { did.append(text); if v.shift == .on { v.setShift(.off, manual: false) } }
  func keyboardView(_ v: KeyboardView, action: KeyAction) {
    did.append("\(action)")
    if case .page(let p) = action { v.setLayout(layout(p)) }
    if action == .space, v.layout.page != .letters { v.setLayout(layout(.letters)) }  // as the controller does
    if action == .shift { v.setShift(.on, manual: true) }
  }
  func keyboardViewDelete(_ v: KeyboardView, wholeWord: Bool) { did.append("delete") }
  func keyboardView(_ v: KeyboardView, swiped trace: [CGPoint], gesture: Int) { did.append("swipe") }
  func keyboardView(_ v: KeyboardView, moveCursor by: Int) {}
  func keyboardViewKeyDown(_ v: KeyboardView) {}
  func keyboardViewHeldMic(_ v: KeyboardView) { history += 1 }

  var layout: (KeyboardPage) -> KeyboardLayout = { KeyboardLayout(width: 402, page: $0, nextKeyboardKey: false) }
  lazy var view: KeyboardView = {
    let layout = layout(.letters)
    let v = KeyboardView(layout: layout)
    v.frame = CGRect(x: 0, y: SuggestionBar.height, width: layout.width, height: layout.height)
    v.delegate = self
    return v
  }()

  func press(_ id: String) throws -> Finger {
    let f = try KeyboardFeelTests().finger(on: id, view)
    view.touchesBegan([f], with: nil)
    return f
  }

  /// Slides to a key of the page now showing, or above the keys.
  func slide(_ f: Finger, to id: String?) throws {
    f.point = try id.map { id in try #require(view.layout.keys.first { $0.id == id }).center } ?? CGPoint(x: 200, y: -60)
    view.touchesMoved([f], with: nil)
  }

  func lift(_ f: Finger) { view.touchesEnded([f], with: nil) }

  func colour(_ id: String) throws -> CGColor? {
    let key = try #require(view.layout.keys.first { $0.id == id })
    return view.layer.sublayers?.first { abs($0.frame.midX - key.center.x) < 1 && abs($0.frame.midY - key.center.y) < 1 }?.backgroundColor
  }

  @Test func numbersShowWhen123IsTouchedAndASlideToAMarkTypesItAndGoesBack() throws {
    let f = try press("page")
    #expect(did == ["page(V2TKeyboardCore.KeyboardPage.numbers)"])
    try slide(f, to: "numbers-(")
    lift(f)
    #expect(did.dropFirst() == ["(", "page(V2TKeyboardCore.KeyboardPage.letters)"])
    #expect(view.layout.page == .letters)
  }

  @Test func aTapOn123StaysOnTheNumbers() throws {
    lift(try press("page"))
    #expect(did == ["page(V2TKeyboardCore.KeyboardPage.numbers)"])
    let f = try press("symbols")  // its place holds another key once the page has changed
    lift(f)
    #expect(view.layout.page == .symbols)
    #expect(did.count == 2)
  }

  /// "at 5" typed fast: the space is still down when the other thumb lands on 123.
  @Test func aSpaceStillDownWhen123LandsKeepsTheNumbers() throws {
    let space = try press("space"), f = try press("page")
    lift(space)
    lift(f)
    #expect(did == ["space", "page(V2TKeyboardCore.KeyboardPage.numbers)"])
    #expect(view.layout.page == .numbers)
  }

  /// The debug log says a letter still down was typed when 123 landed, so the report does not take it for a missing one.
  @Test func theLogHasTheLetterThat123Typed() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-page-log-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = KeyboardDebugLog(directory: dir)
    log.start(until: .distantFuture)
    view.debugLog = log
    let letter = try press("letters-t"), page = try press("page")
    #expect(did.first == "t")
    lift(letter)
    lift(page)
    log.flush(wait: true)
    let lines = String(decoding: try KeyboardDebugLog.merged(in: dir), as: UTF8.self).split(separator: "\n").compactMap {
      try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
    }
    let early = lines.filter { $0["e"] as? String == "rollover" }
    #expect(early.map { $0["key"] as? String } == ["letters-t"])
    #expect(early.map { $0["n"] as? Int } == [1])
    #expect(early.map { $0["by"] as? Int } == [2])
  }

  /// The 13-inch iPad's pages have different keys, so ABC's place shows a letter or space once the letters are back.
  @Test func aTapOnABCOnALargeIPadOnlyTurnsThePage() throws {
    layout = { KeyboardLayout(width: 1024, page: $0, form: .padFull) }
    view.setLayout(layout(.numbers))
    let abc = try #require(view.layout.keys.first { $0.action == .page(.letters) }), letters = layout(.letters)
    let edges = [abc.frame.minX + 2, abc.frame.midX, abc.frame.maxX - 2].flatMap { x in [abc.frame.minY + 2, abc.frame.midY].map { CGPoint(x: x, y: $0) } }
    let p = try #require(edges.first { letters.key(at: $0).map { $0.isCharacter || $0.action == .space } == true })
    let f = Finger()
    f.point = p
    view.touchesBegan([f], with: nil)
    f.point.x += abc.frame.midX > p.x ? 1 : -1  // a finger is never quite still
    view.touchesMoved([f], with: nil)
    lift(f)
    #expect(did == ["page(V2TKeyboardCore.KeyboardPage.letters)"])
    #expect(view.layout.page == .letters)
  }

  /// A domain's choices are narrower than its key: held off its middle, it still types its own.
  @Test func aDomainHeldAtItsEdgeTypesItself() async throws {
    layout = { KeyboardLayout(width: 402, page: $0, nextKeyboardKey: false, field: .web, region: "GB") }
    let domain = try #require(view.layout.keys.first { !$0.menu.isEmpty })
    let f = Finger()
    f.point = CGPoint(x: domain.frame.minX + 3, y: domain.center.y)
    view.touchesBegan([f], with: nil)
    try await Task.sleep(for: .milliseconds(900))  // twice the hold
    f.point.x += 1
    view.touchesMoved([f], with: nil)
    lift(f)
    #expect(did == [".co.uk"])
  }

  @Test func a123TheSystemTakesAwayPutsTheLettersBack() throws {
    let f = try press("page")
    view.touchesCancelled([f], with: nil)
    #expect(view.layout.page == .letters)
  }

  @Test(arguments: ["return", "mic", "shift", "emoji"])
  func slidingAboveTheKeysCallsAKeyOff(id: String) throws {
    let rest = try colour(id)
    let f = try press(id)
    #expect(try colour(id) != rest)
    try slide(f, to: nil)
    #expect(try colour(id) == rest)  // it no longer looks pressed
    lift(f)
    #expect(did == [])
  }

  @Test func comingBackToTheKeyCounts() throws {
    let rest = try colour("return")
    let f = try press("return")
    try slide(f, to: nil)
    try slide(f, to: "return")
    #expect(try colour("return") != rest)
    lift(f)
    #expect(did == ["returnKey"])
  }

  @Test func slidingFromShiftToALetterTypesItsCapital() throws {
    let f = try press("shift")
    try slide(f, to: "letters-g")
    let words = try KeyboardFeelTests().balloon(view).sublayers?.compactMap { ($0 as? CATextLayer)?.string as? String }
    #expect(words == ["G"])
    lift(f)
    #expect(did == ["shift", "G"])
  }

  /// Holding the mic opens the recent dictations; a finger that slid off it opens nothing.
  @Test func aFingerThatSlidOffTheMicDoesNotHoldIt() async throws {
    let f = try press("mic")
    try slide(f, to: "letters-m")
    try await Task.sleep(for: .milliseconds(900))  // twice the hold
    #expect(history == 0)
    lift(f)
    #expect(did == [])
  }
}
