import Testing
import UIKit
@testable import V2TKeyboardCore

/// Holding the space bar to dictate: letting go of a still finger is a tap on the mic key; sliding is the cursor's.
@MainActor final class SpaceHoldTests: KeyboardViewDelegate {
  typealias Finger = KeyboardFeelTests.Finger

  var actions: [KeyAction] = [], cursor = 0, held = 0, typed = ""
  var choices: [DictationPlace] = []
  var history = 0
  func keyboardViewHeldMic(_ v: KeyboardView) { history += 1 }
  func keyboardView(_ v: KeyboardView, dictateIn place: DictationPlace) { choices.append(place) }
  func keyboardView(_ v: KeyboardView, typed text: String, at point: CGPoint?, landed: TimeInterval?) { typed += text }
  func keyboardView(_ v: KeyboardView, action: KeyAction) { actions.append(action) }
  func keyboardViewDelete(_ v: KeyboardView, wholeWord: Bool) {}
  func keyboardView(_ v: KeyboardView, swiped trace: [CGPoint], gesture: Int) {}
  func keyboardView(_ v: KeyboardView, moveCursor by: Int) { cursor += by }
  func keyboardViewKeyDown(_ v: KeyboardView) {}
  func keyboardViewSpaceWillDictate(_ v: KeyboardView) { held += 1 }

  lazy var view: KeyboardView = {
    let layout = KeyboardLayout(width: 402, nextKeyboardKey: false, micKey: .off)
    let v = KeyboardView(layout: layout, spaceDictates: true)
    v.micHoldOpensHistory = false
    v.frame = CGRect(x: 0, y: SuggestionBar.height, width: layout.width, height: layout.height)
    v.delegate = self
    return v
  }()

  func press(_ id: String) throws -> Finger {
    let f = try KeyboardFeelTests().finger(on: id, view)
    view.touchesBegan([f], with: nil)
    return f
  }

  func move(_ f: Finger, by dx: CGFloat, _ dy: CGFloat = 0) {
    f.point.x += dx
    f.point.y += dy
    view.touchesMoved([f], with: nil)
  }

  func until(_ done: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !done(), .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(done())
  }

  /// A finger held on space until letting go would dictate.
  func hold() async throws -> Finger {
    let f = try press("space")
    try await until { held == 1 }
    #expect(!view.spaceHint.isHidden)
    return f
  }

  @Test func onlyTheFullSpaceBarWithoutAMicShowsTheWideWaveform() throws {
    func markWidth() throws -> CGFloat {
      let key = try #require(view.layout.keys.first { $0.action == .space })
      let space = try #require(view.layer.sublayers?.first { $0.frame.contains(key.center) && $0.backgroundColor != nil })
      let mark = try #require(space.sublayers?.first { !($0 is CATextLayer) && $0.contents != nil })
      let image = try #require(mark.contents) as! CGImage
      return CGFloat(image.width) / mark.contentsScale
    }

    #expect(try markWidth() == 52)  // the guide's 52 × 16 pt waveform
    let regular = V2TMark.glyph(height: 16)
    let compact = CGFloat(try #require(regular.cgImage).width) / regular.scale
    for side in [MicKeyPlace.left, .right] {
      view.setLayout(KeyboardLayout(width: 402, micKey: side))
      #expect(try markWidth() == compact)
    }
    view.setLayout(KeyboardLayout(width: 320, micKey: .off, field: .email))
    #expect(try markWidth() == compact)
    view.setLayout(KeyboardLayout(width: 402, micKey: .off))
    #expect(try markWidth() == 52)
  }

  @Test func lettingGoOfAStillFingerIsATapOnTheMicKey() async throws {
    let f = try await hold()
    #expect(actions == [])
    view.touchesEnded([f], with: nil)
    #expect(actions == [.mic])  // and no space
    #expect(view.spaceHint.isHidden)
  }

  @Test func aDriftingFingerIsStill() async throws {
    let f = try await hold()
    move(f, by: 7, 7)  // 9.9 pt
    #expect(!view.spaceHint.isHidden)
    view.touchesEnded([f], with: nil)
    #expect(actions == [.mic])
    #expect(cursor == 0)
  }

  @Test func aSlideMovesTheCursorAndNeverDictates() async throws {
    let f = try await hold()
    move(f, by: -40)
    #expect(cursor == -4)
    #expect(view.spaceHint.isHidden)
    move(f, by: 40)  // back where it was
    view.touchesEnded([f], with: nil)
    #expect(actions == [])
  }

  /// One frame's movements, delivered together.
  final class Batch: UIEvent {
    var samples: [UITouch] = []
    override func coalescedTouches(for touch: UITouch) -> [UITouch]? { samples }
  }

  @Test func aSlideThereAndBackWithinOneFrameNeverDictates() async throws {
    let f = try await hold()
    let out = Finger(), batch = Batch()
    out.point = CGPoint(x: f.point.x + 30, y: f.point.y)
    batch.samples = [out, f]
    view.touchesMoved([f], with: batch)
    view.touchesEnded([f], with: nil)
    #expect(actions == [])
  }

  @Test func aSlideThereAndBackBeforeTheHoldNeverDictates() async throws {
    let f = try press("space")
    move(f, by: 30)
    move(f, by: -30)
    try await Task.sleep(for: .seconds(2 * KeyboardView.dictationHold))
    view.touchesEnded([f], with: nil)
    #expect(held == 0)
    #expect(actions == [])
  }

  /// A flick whose last movement comes only with the lift.
  @Test func aFingerThatLiftsElsewhereDoesNotDictate() async throws {
    let key = try #require(view.layout.keys.first { $0.id == "space" })
    let space = try #require(view.layer.sublayers?.first { $0.backgroundColor != nil && $0.frame.insetBy(dx: -1, dy: -1).contains(key.frame) })
    let atRest = space.backgroundColor
    let f = try await hold()
    #expect(space.backgroundColor != atRest)
    f.point.x += 40
    view.touchesEnded([f], with: nil)
    #expect(actions == [])
    #expect(space.backgroundColor == atRest)
  }

  /// The hold's timer runs before a lift that waited for a busy main thread; the touches' own times say it was a tap.
  @Test func aTapSeenLateIsStillASpaceAndLoggedAsATap() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let log = KeyboardDebugLog(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    log.start(until: .distantFuture)
    view.debugLog = log
    let late = try await hold()
    late.lifted = late.landed + 0.1
    view.touchesEnded([late], with: nil)
    held = 0
    view.touchesEnded([try await hold()], with: nil)
    #expect(actions == [.space, .mic])
    log.flush(wait: true)
    let lines = try String(contentsOf: dir.appending(path: KeyboardDebugLog.fileName), encoding: .utf8)
    let verdicts = try lines.split(separator: "\n").compactMap {
      (try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["verdict"] as? String
    }
    #expect(verdicts == ["tap", "dictate"])
  }

  @Test(arguments: [DictationPlace.background, .keyboard])
  func releaseChoosesTheDefaultAndSlidingUpChoosesTheOther(first: DictationPlace) async throws {
    view.dictationDefault = first
    view.touchesEnded([try await hold()], with: nil)
    held = 0
    let f = try await hold()
    move(f, by: 7, -32)
    #expect(!view.spaceHint.isHidden)
    view.touchesEnded([f], with: nil)
    #expect(choices == [first, first.other])
    #expect(actions.isEmpty && cursor == 0 && view.spaceHint.isHidden)
  }

  @Test func comingBackDownRestoresTheReleaseChoice() async throws {
    view.dictationDefault = .background
    let f = try await hold()
    move(f, by: 0, -30)
    move(f, by: 0, 26)
    view.touchesEnded([f], with: nil)
    #expect(choices == [.background])
  }

  @Test func sidewaysFirstStaysWithTheCursorEvenIfTheThumbThenMovesUp() async throws {
    view.dictationDefault = .background
    let f = try await hold()
    move(f, by: -40, -12)
    move(f, by: 0, -50)
    view.touchesEnded([f], with: nil)
    #expect(cursor == -4 && choices.isEmpty && actions.isEmpty)
  }

  @Test func micAndSpaceOfferTheSameVoiceOverChoices() throws {
    view.setLayout(KeyboardLayout(width: 402, micKey: .left))
    view.dictationDefault = .background
    for id in ["mic", "space"] {
      let key = try #require(view.accessibilityElements?.compactMap { $0 as? KeyElement }.first { $0.key?.id == id })
      let menu = try #require(key.accessibilityCustomActions)
      #expect(menu.map(\.name) == ["Dictate in the background", "Dictate in the keyboard"])
      for item in menu { #expect(item.actionHandler?(item) == true) }
    }
    #expect(choices == [.background, .keyboard, .background, .keyboard])
  }

  @Test func emojiSearchDisablesTheMicUntilTheDocumentHasTheKeysAgain() async throws {
    view.setLayout(KeyboardLayout(width: 402, micKey: .right))
    view.dictationDefault = .background
    let mic = try #require(view.accessibilityElements?.compactMap { $0 as? KeyElement }.first { $0.key?.id == "mic" })
    view.micEnabled = false
    #expect(mic.accessibilityCustomActions == nil)
    #expect(!mic.accessibilityActivate())
    let ignored = try press("mic")
    view.touchesEnded([ignored], with: nil)
    #expect(actions.isEmpty && choices.isEmpty && held == 0)

    view.micEnabled = true
    #expect(mic.accessibilityCustomActions?.count == 2)
    let active = try press("mic")
    try await until { held == 1 }
    view.touchesEnded([active], with: nil)
    #expect(choices == [.background])
  }

  @Test func micAcceptsAnUpwardLiftButCancelsOnASidewaysSlide() async throws {
    view.setLayout(KeyboardLayout(width: 402, micKey: .left))
    view.dictationDefault = .background
    let first = try press("mic")
    try await until { held == 1 }
    first.point.y -= 30
    view.touchesEnded([first], with: nil)
    let next = try press("mic")
    try await until { held == 2 }
    move(next, by: 40)
    view.touchesEnded([next], with: nil)
    #expect(choices == [.keyboard])
    #expect(view.spaceHint.isHidden && actions.isEmpty && cursor == 0)
  }

  @Test func micWithOnlyBackgroundDictatesOnReleaseInsteadOfOpeningHistory() async throws {
    view.setLayout(KeyboardLayout(width: 402, micKey: .right))
    let f = try press("mic")
    try await until { held == 1 || history == 1 }
    #expect(history == 0 && actions.isEmpty && choices.isEmpty)
    #expect(!view.spaceHint.isHidden && view.spaceHint.frame.maxX <= view.bounds.maxX)
    view.touchesEnded([f], with: nil)
    #expect(actions == [.mic] && choices.isEmpty && view.spaceHint.isHidden)
  }

  @Test func floatingPadMicStillOpensHistoryAndDoesNotDictate() async throws {
    view.setLayout(KeyboardLayout(width: 402, micKey: .right))
    view.micHoldOpensHistory = true
    let f = try press("mic")
    try await until { held == 1 || history == 1 }
    view.touchesEnded([f], with: nil)
    #expect(history == 1 && held == 0 && actions.isEmpty && choices.isEmpty)
  }

  @Test func eligibilityLostBeforeAHoldLeavesTheOldSpaceGesture() async throws {
    view.dictationDefault = .background
    view.canChooseRecorder = { false }
    view.touchesEnded([try await hold()], with: nil)
    #expect(choices.isEmpty && actions == [.mic])
  }

  /// With only one recorder, the finger can still leave the space bar to call off dictation.
  @Test func aFingerThatMovesUpDoesNotDictate() async throws {
    let f = try await hold()
    move(f, by: 0, -30)
    view.touchesEnded([f], with: nil)
    #expect(actions == [])
    #expect(cursor == 0)
  }

  @Test func aSlideUnderWayBeforeTheHoldNeverDictates() async throws {
    let f = try press("space")
    move(f, by: 30)
    try await until {
      move(f, by: cursor == 0 ? 10 : 0)
      return cursor != 0
    }
    view.touchesEnded([f], with: nil)
    #expect(held == 0)
    #expect(actions == [])
  }

  @Test func anotherFingerTypingStopsTheDictation() async throws {
    let f = try await hold()
    let q = try press("letters-q")
    view.touchesEnded([q], with: nil)
    #expect(typed == "q")
    view.touchesEnded([f], with: nil)
    #expect(actions == [])
  }

  @Test func aTouchTheSystemTakesAwayDoesNotDictate() async throws {
    let f = try await hold()
    view.touchesCancelled([f], with: nil)
    #expect(actions == [])
    #expect(view.spaceHint.isHidden)
  }

  @Test(arguments: [true, false])
  func anExplicitChoiceOutranksBothTheWarmSessionAndAPreparedLocalModel(warm: Bool) {
    #expect(DictationPlace.route(.keyboard, warm: warm, missing: false, canRecord: true) == .keyboard)
    #expect(DictationPlace.route(.keyboard, warm: warm, missing: true, canRecord: true) == .cannotRecordHere)
    #expect(DictationPlace.route(.keyboard, warm: warm, missing: false, canRecord: false) == .cannotRecordHere)
    #expect(DictationPlace.route(.background, warm: warm, missing: false, canRecord: true) == (warm ? .warmSession : .openApp))
    #expect(DictationPlace.route(nil, warm: warm, missing: false, canRecord: true) == (warm ? .warmSession : .keyboard))
  }

  @Test func aTapTypesASpace() throws {
    view.touchesEnded([try press("space")], with: nil)
    #expect(actions == [.space])
  }

  /// Today's keyboard: a held space bar is the cursor's alone.
  @Test func withoutTheSettingAHoldDoesNothing() async throws {
    view.spaceDictates = false
    let f = try press("space")
    try await Task.sleep(for: .seconds(0.7))  // past the cursor's own 0.45 s
    view.touchesEnded([f], with: nil)
    #expect(held == 0)
    #expect(actions == [])
  }

  @Test func theSwitchShowsAtOnce() async throws {
    let feel = KeyboardFeelTests()
    try await feel.onScreen(view) {
      let f = try await hold()
      CATransaction.flush()
      #expect(feel.animated(view.layer) == [])
      move(f, by: 40)
      CATransaction.flush()
      #expect(feel.animated(view.layer) == [])
      view.touchesEnded([f], with: nil)
      CATransaction.flush()
      #expect(feel.animated(view.layer) == [])
    }
  }

  /// With the red key gone, VoiceOver dictates from the space bar's actions.
  @Test func voiceOverDictatesFromTheSpaceBar() throws {
    let space = try #require(view.accessibilityElements?.compactMap { $0 as? KeyElement }.first { $0.key?.action == .space })
    let dictate = try #require(space.accessibilityCustomActions?.first)
    #expect(space.accessibilityLabel == "space" && dictate.name == "Dictate")
    #expect(dictate.actionHandler?(dictate) == true)
    #expect(actions == [.mic])
  }
}
