import AppKit
import Testing
import V2TDictation
import V2TStore

@testable import V2TMac

/// Real events, handed to the listener as macOS would: nothing is pressed on the Mac, and no permission is needed.
@Suite(.timeLimit(.minutes(1))) struct KeyListenerTests {
  let listener: KeyListener, commands: AsyncStream<DictationCommand>

  init() throws { (listener, commands) = try Self.listening(for: "fn") }

  static func listening(for hotkey: String) throws -> (KeyListener, AsyncStream<DictationCommand>) {
    let (commands, sent) = AsyncStream.makeStream(of: DictationCommand.self)
    return (KeyListener(hotkey: try Hotkey(hotkey), isPaused: { false }, send: { sent.yield($0) }), commands)
  }

  func next(_ count: Int) async -> [DictationCommand] { await commands.prefix(count).reduce(into: []) { $0.append($1) } }

  func key(_ code: CGKeyCode, down: Bool = true, _ flags: CGEventFlags = [], repeats: Bool = false, own: Bool = false) throws -> CGEvent {
    let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
    event.flags = flags
    event.setIntegerValueField(.keyboardEventAutorepeat, value: repeats ? 1 : 0)
    if own { event.setIntegerValueField(.eventSourceUserData, value: KeyListener.ownKeys) }
    return event
  }

  func fn(down: Bool, on other: KeyListener? = nil) throws -> Bool {
    let event = try key(63, down: down, down ? .maskSecondaryFn : [])
    event.type = .flagsChanged
    return (other ?? listener).handle(.flagsChanged, event)
  }

  @Test func showsAHeldKeyAndForgetsACancelledDictationWithNoOtherKey() async throws {
    let began = ContinuousClock.now
    #expect(try !fn(down: true))
    #expect(await next(2) == [.open(1), .show])
    #expect(ContinuousClock.now - began >= .seconds(DictationKeys.hold))
    #expect(try listener.handle(.keyDown, key(53)) && listener.handle(.keyUp, key(53, down: false)))
    #expect(await next(2) == [.cancel, .forget])
    #expect(ContinuousClock.now - began >= .seconds(DictationKeys.undoWindow))
  }

  @Test func leavesTheKeysItPressesItselfAlone() async throws {
    _ = try fn(down: true)
    #expect(try !listener.handle(.keyDown, key(9, .maskCommand, own: true)))
    #expect(await next(2) == [.open(1), .show], "not a shortcut")
  }

  @Test func readsAShortcutFromTheEvent() async throws {
    let (listener, commands) = try Self.listening(for: "ctrl+m")
    #expect(try !listener.handle(.keyDown, key(46, .maskControl, repeats: true)))
    #expect(try listener.handle(.keyDown, key(46, [.maskControl, .maskAlphaShift])))
    #expect(try listener.handle(.keyDown, key(46, .maskControl, repeats: true)))
    #expect(try listener.handle(.keyUp, key(46, down: false, .maskControl)))
    #expect(await commands.prefix(2).reduce(into: []) { $0.append($1) } == [.open(1), .drop(isTap: true)])
  }

  @Test func aVolumeKeyMakesItAShortcut() async throws {
    func volumeUp(_ state: Int) throws -> CGEvent {
      let event = NSEvent.otherEvent(
        with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
        data1: state << 8, data2: -1)
      return try #require(event?.cgEvent)
    }
    let media = try #require(CGEventType(rawValue: 14))
    _ = try (fn(down: true), listener.handle(media, volumeUp(0x0A)), listener.handle(media, volumeUp(0x0B)), fn(down: false))
    _ = try (fn(down: true), listener.handle(media, volumeUp(0x0B)), fn(down: false))  // let go only: no key
    #expect(await next(4) == [.open(1), .drop(isTap: false), .open(2), .drop(isTap: true)])
  }

  @Test func stopsOnceItHasSentWhatTheKeysAsked() throws {
    final class Commands: @unchecked Sendable {  // written before `stop` returns, read after
      var all: [DictationCommand] = []
    }
    let commands = Commands(), isStopping = DispatchSemaphore(value: 0)
    let listener = KeyListener(hotkey: try Hotkey("ctrl+m"), isPaused: { false }) {
      if case .open = $0 { isStopping.wait() }
      commands.all.append($0)
    }
    _ = try (listener.handle(.keyDown, key(46, .maskControl)), listener.handle(.keyUp, key(46, down: false, .maskControl)))
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { isStopping.signal() }
    listener.stop()
    #expect(commands.all == [.open(1), .drop(isTap: true)])
  }

  @Test func aCommandMayBeAnsweredAtOnce() async throws {
    final class Recorder: @unchecked Sendable { weak var listener: KeyListener? }
    let recorder = Recorder(), (answers, sent) = AsyncStream.makeStream(of: Bool.self)
    let listener = KeyListener(hotkey: try Hotkey("fn"), isPaused: { false }) {
      if case .open(let id) = $0 { sent.yield(recorder.listener!.end(id)) }  // the microphone did not open
    }
    recorder.listener = listener
    DispatchQueue.global().async { _ = try? fn(down: true, on: listener) }  // which never returns where the two wait for each other
    #expect(await answers.first { _ in true } == true)
  }

  @Test func theWakePhraseStartsOneUnlessTheKeyHas() async throws {
    #expect(listener.wake() && !listener.wake())
    listener.fallSilent(1)
    #expect(await next(2) == [.wake(1), .stop])
    #expect(listener.end(1))
    _ = try fn(down: true)
    #expect(!listener.wake())
    #expect(await next(1) == [.open(2)])
  }

  /// A keyboard that says what a test wants, and how often it was looked at.
  final class Keyboard: @unchecked Sendable {
    private let lock = NSLock()
    private var isUp: (Int) -> Bool = { _ in false }, looks = 0, counts: [CGEventType: Int] = [:], sent: [DictationCommand] = []

    func put(_ listener: KeyListener) {
      listener.keyboard = .init(
        flags: { [self] in
          lock.withLock {
            looks += 1
            return isUp(looks) ? 0 : CGEventFlags([.maskSecondaryFn, .maskControl]).rawValue
          }
        }, isDown: { _ in true }, count: { [self] type in lock.withLock { counts[type, default: 0] } })
    }
    func count(_ type: CGEventType, _ more: Int = 1) { lock.withLock { counts[type, default: 0] += more } }
    func letGo(_ isUp: @escaping (Int) -> Bool) { lock.withLock { (self.isUp, looks) = (isUp, 0) } }
    func send(_ command: DictationCommand) { lock.withLock { sent.append(command) } }
    var commands: [DictationCommand] { lock.withLock { sent } }
    var looked: Int { lock.withLock { looks } }
  }

  /// `unheard` is what macOS had counted before and not given; `then`, what comes once macOS has the key as up: at each
  /// look, or at every other one.
  @Test(arguments: [
    ("its release was missed", "fn", 0, ["change"], true, true),
    ("the release of a shortcut's key was missed", "ctrl+m", 0, ["key"], true, true),
    ("the release of its modifier was missed", "ctrl+m", 0, ["change"], true, true),
    ("its release was read as a press", "fn", 0, ["change", "press"], true, true),
    ("v2t's own key made macOS forget it", "fn", 0, ["change", "own"], true, false),
    ("another key's release was missed", "fn", 0, ["key"], true, false),
    ("another release was missed, before it", "fn", 1, [], true, false),
    ("up at every other look", "fn", 0, ["change"], false, false),
  ] as [(String, String, Int, [String], Bool, Bool)])
  func looksWhetherAHeldKeyIsUp(
    name: String, hotkey: String, unheard: Int, then: [String], eachLook: Bool, ends: Bool
  ) async throws {
    let keyboard = Keyboard(), listener = KeyListener(hotkey: try Hotkey(hotkey), isPaused: { false }, send: keyboard.send)
    keyboard.put(listener)
    keyboard.count(.flagsChanged, unheard + 1)
    _ = try fn(down: true, on: listener)
    if hotkey != "fn" { _ = try listener.handle(.keyDown, key(46, .maskControl)) }
    while keyboard.commands.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
    for step in then {
      switch step {
      case "change": keyboard.count(.flagsChanged)
      case "key": keyboard.count(.keyUp)
      case "press": _ = try fn(down: true, on: listener)
      default: _ = try listener.handle(.flagsChanged, key(55, own: true))
      }
    }
    keyboard.letGo { eachLook || !$0.isMultiple(of: 2) }
    while keyboard.looked < 6, !keyboard.commands.contains(.stop) { try await Task.sleep(for: .milliseconds(5)) }
    listener.stop()
    #expect(keyboard.commands == [.open(1), .show] + (ends ? [.stop] : []), "\(name)")
  }

  @Test func looksTwiceBeforeATapIsAHold() { #expect(KeyListener.look * 2 < DictationKeys.hold) }

  @Test func endsAHoldItMissedTheEndOf() async throws {
    _ = try fn(down: true)
    #expect(await next(2) == [.open(1), .show])
    #expect(try !listener.handle(.tapDisabledByTimeout, key(0)))
    #expect(await next(1) == [.stop], "Fn is up on this Mac")
    #expect(listener.end(1) && !listener.end(1))
  }
}
