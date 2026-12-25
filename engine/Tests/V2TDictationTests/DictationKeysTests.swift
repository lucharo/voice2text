import Testing
import V2TDictation
import V2TStore

private let command: UInt64 = 1 << 20, control: UInt64 = 1 << 18, option: UInt64 = 1 << 19, shift: UInt64 = 1 << 17
private let fn: UInt64 = 1 << 23, escape = 53, z = 6, u = 32, m = 46

/// A keyboard with v2t's hotkey on it.
private final class Keyboard {
  var keys: DictationKeys, isPaused = false

  init(_ hotkey: String = "fn") throws { keys = DictationKeys(hotkey: try Hotkey(hotkey)) }

  func send(_ kind: KeyEvent.Kind, _ code: Int, _ flags: UInt64 = 0, repeats: Bool = false, at: Double) -> (isKept: Bool, commands: [DictationCommand]) {
    keys.handle(KeyEvent(kind, code: code, flags: flags, isRepeat: repeats, at: at), isPaused: isPaused)
  }
  func down(_ code: Int, _ flags: UInt64 = 0, repeats: Bool = false, at: Double = 0) -> Bool {
    send(.down, code, flags, repeats: repeats, at: at).isKept
  }
  func up(_ code: Int, _ flags: UInt64 = 0, at: Double = 0) -> Bool { send(.up, code, flags, at: at).isKept }
  func press(at: Double) -> [DictationCommand] { send(.modifier, 63, fn, at: at).commands }
  func release(at: Double) -> [DictationCommand] { send(.modifier, 63, at: at).commands }
  func type(_ code: Int, _ flags: UInt64 = 0, at: Double) -> [DictationCommand] {
    send(.down, code, flags, at: at).commands + send(.up, code, flags, at: at).commands
  }
  func advance(to now: Double) -> [DictationCommand] { keys.advance(to: now) }
  func undo(at now: Double) -> [DictationCommand] { keys.undo(at: now) }
  func end(_ id: Int) -> Bool { keys.end(id) }
  func catchUp(flags: UInt64, isDown: @escaping (Int) -> Bool, at now: Double) -> [DictationCommand] {
    keys.catchUp(flags: flags, isDown: isDown, at: now)
  }
}

@Suite struct DictationKeysTests {
  @Test func recordsFromThePressAndShowsItOnceHeld() throws {
    let board = try Keyboard()
    #expect(board.press(at: 100) == [.open(1)])
    #expect(board.keys.deadline == 100.5)
    #expect(board.advance(to: 100.4) == [])
    #expect(board.advance(to: 100.5) == [.show])
    #expect(board.type(u, at: 101) == [], "typing while it records")
    #expect(board.release(at: 103) == [.stop])
  }

  @Test func aHoldIsADictationHoweverLateItsTimerRuns() throws {
    let board = try Keyboard()
    _ = board.press(at: 100)
    #expect(board.release(at: 100.7) == [.show, .stop])

    _ = board.end(1)
    _ = board.press(at: 200)
    #expect(board.type(u, at: 200.7) == [.show])
    #expect(board.release(at: 201) == [.stop])

    _ = (board.end(2), board.press(at: 300))
    #expect(board.press(at: 300.4) == [], "held since the first")
    #expect(board.release(at: 300.6) == [.show, .stop])
  }

  @Test func twoTapsRecordHandsFreeUntilTheNext() throws {
    let board = try Keyboard()
    _ = board.press(at: 100)
    #expect(board.release(at: 100.1) == [.drop(isTap: true)])
    #expect(board.press(at: 100.3) == [.open(2)])
    #expect(board.release(at: 100.4) == [.handsFree(2)])
    #expect(board.type(u, at: 101) == [])
    #expect(board.press(at: 105) == [])
    #expect(board.release(at: 105.1) == [.stop])
  }

  @Test func tapsFarApartDoNothing() throws {
    let board = try Keyboard()
    for n in 1...3 {
      #expect(board.press(at: Double(n)) == [.open(n)])
      #expect(board.release(at: Double(n) + 0.1) == [.drop(isTap: true)])
    }
  }

  @Test(arguments: [(KeyEvent.Kind.down, 126, fn), (.modifier, 56, fn | shift), (.modifier, 57, fn), (.down, escape, fn)])
  func anotherKeyMakesItAShortcutAndNotATap(kind: KeyEvent.Kind, code: Int, flags: UInt64) throws {
    let board = try Keyboard()
    _ = board.press(at: 100)
    let shortcut = board.send(kind, code, flags, at: 100.2)
    #expect(!shortcut.isKept && shortcut.commands == [.drop(isTap: false)])
    #expect(board.release(at: 100.3) == [])
    _ = board.press(at: 100.4)
    #expect(board.release(at: 100.5) == [.drop(isTap: true)], "the first tap, not the second")
  }

  @Test func escapeCancelsWhateverGoesOnAndNeverReachesTheApp() throws {
    let held = try Keyboard()
    _ = held.press(at: 100)
    let late = held.send(.down, escape, at: 100.6)
    #expect(late.isKept && late.commands == [.show, .cancel])
    #expect(held.release(at: 100.7) == [])
    _ = held.press(at: 100.8)
    #expect(held.release(at: 100.9) == [.drop(isTap: true)], "the cancelled press was no tap")

    let handsFree = try Keyboard()
    for at in [100, 100.2] { _ = (handsFree.press(at: at), handsFree.release(at: at + 0.1)) }
    #expect(handsFree.send(.down, escape, at: 101).commands == [.cancel])

    let written = try Keyboard()
    _ = (written.press(at: 100), written.release(at: 102))
    _ = written.press(at: 102.1)  // brushed on the way to Esc
    #expect(written.send(.down, escape, at: 102.2).commands == [.cancel])
    #expect(!written.end(1), "its text must not be pasted")
  }

  @Test func escapeIsKeptUpToItsReleaseAndIsTheAppsOtherwise() throws {
    let board = try Keyboard()
    #expect(!board.down(escape, at: 99) && !board.up(escape, at: 99))
    _ = board.press(at: 100)
    #expect(board.down(escape, at: 101) && board.down(escape, repeats: true, at: 101.5) && board.up(escape, at: 102))
    #expect(!board.down(escape, at: 103) && !board.up(escape, at: 103))

    _ = (board.release(at: 104), board.press(at: 110), board.release(at: 112))
    #expect(board.end(2))
    #expect(!board.down(escape, at: 112.1), "already pasted")
  }

  @Test func commandZBringsBackACancelledDictation() throws {
    let board = try Keyboard()
    #expect(!board.down(z, command, at: 99), "the app's own undo")
    _ = (board.press(at: 100), board.down(escape, at: 101), board.up(escape, at: 101), board.release(at: 101))
    #expect(!board.down(z, at: 102) && !board.down(z, command | shift, at: 102))

    let undo = board.send(.down, z, command | 1 << 16, at: 103)  // Caps Lock changes nothing
    #expect(undo.isKept && undo.commands == [.undo(2)])
    #expect(board.down(z, command, repeats: true, at: 103.5) && board.up(z, at: 104))
    #expect(!board.down(z, command, at: 104.5))
    #expect(!board.end(1), "the cancelled one stays cancelled")
    _ = board.press(at: 105)
    #expect(board.release(at: 105.1) == [.stop], "it came back hands-free")
  }

  @Test func undoLastsFiveSecondsThroughTapsAndShortcutsButNotANewDictation() throws {
    func cancelled() throws -> Keyboard {
      let board = try Keyboard()
      _ = (board.press(at: 100), board.down(escape, at: 101), board.up(escape, at: 101), board.release(at: 101))
      return board
    }
    var board = try cancelled()
    #expect(board.keys.deadline == 106)
    #expect(board.advance(to: 106) == [.forget])
    #expect(board.undo(at: 106) == [])

    board = try cancelled()
    _ = (board.press(at: 102), board.release(at: 102.1), board.press(at: 103), board.type(126, at: 103.1), board.release(at: 103.2))
    #expect(board.undo(at: 104) == [.undo(4)])

    board = try cancelled()
    _ = board.press(at: 102)
    #expect(board.undo(at: 102.1) == [.drop(isTap: false), .undo(3)], "from the pill")
    #expect(board.release(at: 102.2) == [])

    board = try cancelled()
    _ = board.press(at: 105.8)
    #expect(board.send(.down, 126, fn, at: 106.1).commands == [.drop(isTap: false)], "not let go under a press")
    #expect(board.advance(to: 106.2) == [.forget])

    board = try cancelled()
    _ = (board.press(at: 102), board.release(at: 104), board.end(2))
    #expect(board.undo(at: 104.1) == [])
  }

  @Test func commandZWorksWithCommandAsTheHotkey() throws {
    let board = try Keyboard("cmd_l")
    _ = (board.send(.modifier, 55, command, at: 100), board.down(escape, at: 101), board.up(escape, at: 101), board.send(.modifier, 55, at: 101))
    #expect(board.send(.modifier, 55, command, at: 102).commands == [.open(2)])
    let undo = board.send(.down, z, command, at: 102.1)
    #expect(undo.isKept && undo.commands == [.drop(isTap: false), .undo(3)])
    #expect(board.send(.modifier, 55, at: 102.2).commands == [], "letting Command go does not stop it")
  }

  @Test func startsNothingWhileTheLastDictationIsWritten() throws {
    let board = try Keyboard()
    _ = (board.press(at: 100), board.release(at: 102))
    for at in [102.1, 102.3] { #expect(board.press(at: at) + board.release(at: at + 0.1) == []) }
    #expect(board.press(at: 103) + board.release(at: 104) == [])
    _ = (board.press(at: 104.1), board.release(at: 104.2), board.press(at: 104.4))
    #expect(board.end(1))
    #expect(board.release(at: 104.5) == [.handsFree(2)], "written by the second tap")

    let tapped = try Keyboard()
    _ = (tapped.press(at: 100), tapped.release(at: 102))
    for at in [102.1, 102.2] { _ = (tapped.press(at: at), tapped.release(at: at + 0.05)) }
    _ = (tapped.end(1), tapped.press(at: 102.4))
    #expect(tapped.release(at: 102.5) == [.drop(isTap: true)], "a third tap is a first one again")
  }

  @Test func triesAMicrophoneThatDidNotOpenOnceMoreOnTheSecondTap() throws {
    let board = try Keyboard()
    _ = board.press(at: 100)
    #expect(board.end(1))
    #expect(board.release(at: 100.1) == [])
    _ = board.press(at: 100.3)
    #expect(!board.end(1) && board.end(2))
    #expect(board.release(at: 100.4) == [.handsFree(3)])

    #expect(board.end(3))
    _ = (board.press(at: 200), board.end(4))
    #expect(board.release(at: 202) == [], "nothing was recorded")
  }

  @Test func tellsTheRightModifierFromTheLeftWhereTheKeyboardSays() throws {
    let left: UInt64 = command | 0x08, right: UInt64 = command | 0x10
    let board = try Keyboard("cmd_r")
    #expect(board.send(.modifier, 55, left, at: 100).commands == [])
    #expect(board.send(.modifier, 54, left | right, at: 101).commands == [.open(1)])
    #expect(board.send(.modifier, 54, left, at: 103).commands == [.show, .stop], "the left one is still down")

    _ = board.end(1)
    #expect(board.send(.modifier, 54, command, at: 200).commands == [.open(2)])
    #expect(board.send(.modifier, 54, at: 202).commands == [.show, .stop])
  }

  @Test func aShortcutRecordsHeldOrTappedTwiceLikeAModifier() throws {
    let board = try Keyboard("ctrl+m")
    #expect(board.send(.down, m, control, at: 100).commands == [.open(1)])
    #expect(board.type(u, at: 100.1) == [], "it is a whole shortcut already")
    #expect(board.send(.up, m, control, at: 101).commands == [.show, .stop])

    _ = board.end(1)
    for (at, last) in [(200.0, DictationCommand.drop(isTap: true)), (200.3, .handsFree(3))] {
      _ = board.down(m, control, at: at)
      #expect(board.send(.up, m, control, at: at + 0.1).commands == [last])
    }
    #expect(board.type(m, control, at: 205) == [.stop])

    _ = board.end(3)
    #expect(board.type(m, control, at: 300.1) == [.open(4), .drop(isTap: true)], "a first tap")
    _ = board.down(m, control, at: 300.2)
    let cancelled = board.send(.down, escape, control, at: 300.25)
    #expect(cancelled.isKept && cancelled.commands == [.cancel])
    #expect(board.send(.up, m, control, at: 300.3).commands == [])
    #expect(board.send(.down, m, control, at: 300.4).commands == [.open(6)])
    #expect(board.undo(at: 300.41) == [], "it records")
    #expect(board.send(.up, m, control, at: 300.45).commands == [.drop(isTap: true)], "no tap before Esc counts")
  }

  @Test func keepsOnlyAnExactShortcutFromTheAppUpToItsRelease() throws {
    let board = try Keyboard("cmd+u")
    #expect(!board.down(u) && !board.down(u, command | shift) && !board.down(u, command, repeats: true))
    // Caps Lock, and what macOS adds to arrows and function keys
    #expect(board.down(u, command | 1 << 16 | 1 << 21 | fn) && board.down(u, command, repeats: true))
    #expect(!board.down(0, command) && !board.up(0, command))
    #expect(board.up(u, command) && !board.up(u, command))
  }

  @Test func lettingAModifierGoEndsAShortcutOnce() throws {
    let board = try Keyboard("ctrl+alt+m")
    _ = board.down(m, control | option, at: 100)
    let released = board.send(.modifier, 58, control, at: 101)
    #expect(!released.isKept && released.commands == [.show, .stop])
    #expect(board.down(m, repeats: true, at: 101.1), "the app never got its press")
    let up = board.send(.up, m, at: 101.2)
    #expect(up.isKept && up.commands == [])
    #expect(!board.down(m, at: 102))
  }

  @Test func keepsTheReleaseOfAShortcutSinceReplaced() throws {
    let board = try Keyboard("cmd+u")
    _ = board.down(u, command, at: 100)
    board.keys.use(try Hotkey("ctrl+m"))
    #expect(board.down(u, command, repeats: true, at: 100.05) && board.up(u, command, at: 100.1))
    #expect(!board.down(u, command, at: 101))
    #expect(board.down(m, control, at: 102))
  }

  @Test func aHoldEndsWithTheHotkeyItBeganWith() throws {
    let board = try Keyboard()
    _ = board.press(at: 100)
    board.keys.use(try Hotkey("ctrl+m"))
    #expect(board.release(at: 101) == [.show, .stop])
    #expect(!board.down(m, control, at: 101.5), "the text is still to come")
    #expect(board.end(1))
    #expect(board.press(at: 102) == [] && board.release(at: 103) == [])
    #expect(board.down(m, control, at: 104))
  }

  @Test func theLateReleaseOfAReplacedShortcutEndsNoOtherHold() throws {
    let board = try Keyboard("ctrl+m")
    _ = board.down(m, control, at: 100)
    #expect(board.send(.modifier, 59, at: 101).commands == [.show, .stop])
    _ = board.end(1)
    board.keys.use(try Hotkey("fn"))
    #expect(board.press(at: 102) == [.open(2)])
    let late = board.send(.up, m, fn, at: 103)
    #expect(late.isKept && late.commands == [.show])
    #expect(board.release(at: 104) == [.stop])
  }

  @Test func leavesTheHotkeyToSettingsWhileItRecordsAShortcut() throws {
    let held = try Keyboard()
    held.isPaused = true
    #expect(held.press(at: 100) == [])
    held.isPaused = false
    #expect(held.release(at: 100.1) == [])
    _ = held.press(at: 100.3)
    #expect(held.release(at: 100.4) == [.drop(isTap: true)], "the paused press was no tap")

    let chord = try Keyboard("cmd+u")
    chord.isPaused = true
    #expect(!chord.down(u, command, at: 100) && !chord.up(u, command, at: 100.1))
    chord.isPaused = false
    _ = chord.down(u, command, at: 101)
    chord.isPaused = true  // a hold under way still ends
    #expect(chord.down(u, command, repeats: true, at: 102))
    #expect(chord.send(.up, u, command, at: 103).commands == [.stop])
  }

  @Test func aFreshPressCountsWhereTheLastReleaseWasMissed() throws {
    let board = try Keyboard()
    _ = board.press(at: 100)
    #expect(board.send(.down, escape, at: 101).commands == [.show, .cancel])
    #expect(board.send(.down, z, command, at: 102).commands == [.undo(2)])
    #expect(board.send(.down, escape, at: 103).commands == [.cancel])
    #expect(board.send(.down, z, command, at: 104).commands == [.undo(3)])
    #expect(!board.down(z, command, at: 105), "nothing to undo")
    #expect(!board.down(z, command, repeats: true, at: 106))
  }

  @Test func aReleaseWhosePressWasMissedIsTheApps() throws {
    let board = try Keyboard()
    _ = (board.press(at: 100), board.down(escape, at: 101))
    #expect(board.up(escape, at: 101.1) && !board.up(escape, at: 102))
    _ = board.down(z, command, at: 103)
    #expect(board.up(z, command, at: 103.1) && !board.up(z, command, at: 104))
  }

  @Test func saysWhetherTheKeysHaveTheHotkeyUp() throws {
    let one = try Keyboard().keys, chord = try Keyboard("cmd+u").keys, right = try Keyboard("cmd_r").keys
    #expect(one.isUp(flags: command, isDown: { _ in true }) && !one.isUp(flags: fn, isDown: { _ in false }))
    #expect(right.isUp(flags: command | 0x08, isDown: { _ in false }), "the left one is down")
    #expect(!right.isUp(flags: command | 0x18, isDown: { _ in false }))
    #expect(!chord.isUp(flags: command | shift, isDown: { $0 == u }))
    #expect(chord.isUp(flags: command, isDown: { $0 != u }) && chord.isUp(flags: shift, isDown: { $0 == u }))
  }

  @Test func isHeldWhileLettingGoMeansSomething() throws {
    let board = try Keyboard()
    _ = board.press(at: 100)
    #expect(board.keys.isHeld && board.keys.presses == 1)
    _ = board.press(at: 100.1)
    #expect(board.keys.isHeld && board.keys.presses == 2, "its release was missed")
    _ = board.type(u, at: 100.2)
    #expect(!board.keys.isHeld, "a shortcut")
    _ = (board.release(at: 100.3), board.press(at: 101), board.release(at: 101.1), board.press(at: 101.2), board.release(at: 101.3))
    #expect(!board.keys.isHeld, "hands-free")
  }

  @Test func endsAHoldWhoseReleaseWasMissed() throws {
    let held = try Keyboard()
    _ = held.press(at: 100)
    #expect(held.catchUp(flags: fn, isDown: { _ in false }, at: 101) == [.show])
    #expect(held.catchUp(flags: 0, isDown: { _ in false }, at: 102) == [.stop])

    for (flags, isDown) in [(command, false), (0, true)] {
      let chord = try Keyboard("cmd+u")
      _ = chord.down(u, command, at: 100)
      #expect(chord.catchUp(flags: command, isDown: { $0 == u }, at: 101) == [.show])
      #expect(chord.catchUp(flags: flags, isDown: { _ in isDown }, at: 102) == [.stop])
      #expect(chord.up(u, at: 103) == isDown, "still held: its release is still v2t's")
    }

    let pressed = try Keyboard("cmd+u")
    _ = (pressed.down(u, command, at: 100), pressed.advance(to: 101))
    let again = pressed.send(.down, u, command, at: 102)  // a fresh press says the last release was missed
    #expect(again.isKept && again.commands == [.stop])
  }

  @Test func theWakePhraseStartsAHandsFreeOneThatSilenceOrTheKeyEnds() throws {
    let board = try Keyboard()
    #expect(board.keys.wake(at: 100) == [.wake(1)])
    #expect(board.keys.wake(at: 101) == [], "one goes on")
    #expect(board.keys.fallSilent(1, at: 102) == [.stop])
    #expect(board.keys.fallSilent(1, at: 103) == [] && board.keys.wake(at: 103) == [], "it is being written")
    _ = board.end(1)
    #expect(board.keys.wake(at: 104) == [.wake(2)])
    #expect(board.press(at: 105) + board.release(at: 105.1) == [.stop])

    _ = (board.end(2), board.press(at: 200), board.advance(to: 201))
    #expect(board.keys.wake(at: 202) == [] && board.keys.fallSilent(3, at: 202) == [], "the key is held")
    #expect(board.type(escape, at: 203) == [.cancel])
    #expect(board.keys.fallSilent(3, at: 204) == [])
    #expect(board.keys.wake(at: 205) == [.wake(4)])
    #expect(board.undo(at: 206) == [], "too late to undo the last one")
    #expect(board.keys.fallSilent(3, at: 207) == [], "that was another one")
  }

  /// Whatever is pressed, the recorder is never asked for something it cannot do.
  @Test(arguments: ["fn", "cmd_l", "cmd+u"]) func asksForNothingOutOfOrder(hotkey: String) throws {
    let board = try Keyboard(hotkey)
    var random = Random(state: 7), now = 0.0, open = 0, writing = 0, mayUndo = false
    var isShown = false, seen: [String: Int] = [:]
    for _ in 0..<20_000 {
      now += [0.05, 0.1, 0.3, 0.6, 2][Int(random.next() % 5)]
      let flags: UInt64 = [0, fn, command][Int(random.next() % 3)], code = [u, z, escape, 0][Int(random.next() % 4)]
      let commands: [DictationCommand]
      switch random.next() % 9 {
      case 0, 1: commands = board.send(.modifier, [63, 55][Int(random.next() % 2)], flags, at: now).commands
      case 2, 3: commands = board.send(.down, code, flags, repeats: random.next() % 4 == 0, at: now).commands
      case 4: commands = board.send(.up, code, flags, at: now).commands
      case 5: commands = board.undo(at: now)
      case 6 where writing != 0:
        #expect(board.end(writing))
        writing = 0
        continue
      case 6: commands = board.advance(to: now)
      case 7: commands = random.next() % 2 == 0 ? board.keys.wake(at: now) : board.keys.fallSilent(open, at: now)
      default:  // a quick tap of the hotkey
        let (kind, code): (KeyEvent.Kind, Int) = hotkey == "cmd+u" ? (.down, u) : (.modifier, hotkey == "fn" ? 63 : 55)
        commands = board.send(kind, code, fn | command, at: now).commands
          + board.send(kind == .down ? .up : kind, code, at: now + 0.05).commands
      }
      for command in commands {
        seen[String("\(command)".prefix { $0 != "(" }), default: 0] += 1
        switch command {
        case .open(let id):
          #expect(open == 0 && writing == 0)
          (open, isShown) = (id, false)
        case .show:
          #expect(open != 0 && !isShown)
          (isShown, mayUndo) = (true, false)
        case .drop:
          #expect(open != 0 && !isShown)
          open = 0
        case .handsFree(let id):
          #expect(open == id && !isShown || open == 0 && writing == 0)
          (open, isShown, mayUndo) = (id, true, false)
        case .wake(let id):
          #expect(open == 0 && writing == 0)
          (open, isShown, mayUndo) = (id, true, false)
        case .stop:
          #expect(open != 0 && isShown)
          (writing, open) = (open, 0)
        case .cancel:
          #expect(open != 0 || writing != 0)
          (open, writing, mayUndo) = (0, 0, true)
        case .undo(let id):
          #expect(open == 0 && writing == 0 && mayUndo)
          (open, isShown, mayUndo) = (id, true, false)
        case .forget:
          #expect(mayUndo && (open == 0 || isShown))
          mayUndo = false
        }
      }
    }
    #expect(seen.count == 9, "each was asked for at least once: \(seen)")
  }
}

private struct Random: RandomNumberGenerator {  // SplitMix64
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}
