import V2TStore

/// A key event as macOS hands it out: `code` is Apple's virtual key code, `flags` the CGEvent flags after it.
public struct KeyEvent: Sendable {
  /// `modifier` is a modifier key going down or up; `flags` say which.
  public enum Kind: Sendable { case down, up, modifier }

  public var kind: Kind, code: Int, flags: UInt64, isRepeat: Bool, at: Double

  public init(_ kind: Kind, code: Int, flags: UInt64 = 0, isRepeat: Bool = false, at: Double) {
    (self.kind, self.code, self.flags, self.isRepeat, self.at) = (kind, code, flags, isRepeat, at)
  }
}

/// What the keys ask of the recorder, in this order. A dictation's number tells it from the ones before it.
public enum DictationCommand: Equatable, Sendable {
  /// Record, with nothing shown yet: this may still be a tap or a shortcut.
  case open(Int)
  /// The key is held: it is a dictation.
  case show
  /// It was a tap or a shortcut. After a tap the microphone may stay on for a second one.
  case drop(isTap: Bool)
  /// Show this dictation as hands-free, recording first where it is not open yet.
  case handsFree(Int)
  /// The wake phrase was said: a hands-free one that begins with it.
  case wake(Int)
  /// Stop recording and write what was said.
  case stop
  /// Esc: stop whatever goes on, and keep the audio in case it is wanted back.
  case cancel
  /// Go on, hands-free, with the audio of the dictation just cancelled.
  case undo(Int)
  /// Too late to undo: let the cancelled audio go.
  case forget
}

/// The hotkey, Esc and Cmd+Z: hold to talk, tap twice for hands-free and once more to stop (`key_down` to `on_release` in
/// v2t/app.py).
///
/// It goes by the keys and their times alone, never by how far the recorder got: a microphone that opens slowly changes
/// nothing here, and Esc is kept from the front app or passed on at once. The recorder says when a dictation has `end`ed.
public struct DictationKeys: Sendable {
  /// Held this long, a press is a dictation; let go sooner, it is a tap.
  public static let hold = 0.5
  /// Two taps within this time start hands-free.
  public static let doubleTap = 0.5
  /// How long a cancelled dictation can come back.
  public static let undoWindow = 5.0

  public private(set) var hotkey: Hotkey
  private var next: Hotkey?

  private enum Key { case up, down(at: Double), spent }  // spent: down still, but letting go means nothing any more
  private enum Dictation { case none, opening, held, handsFree, processing }

  private var key = Key.up, dictation = Dictation.none, id = 0
  private var lastTap = -Double.infinity, undoUntil: Double?
  /// How often the hotkey has gone down.
  public private(set) var presses = 0
  private var escapeIsKept = false, undoIsKept = false
  /// The hotkey's own key while it is down, kept from the front app, and its modifiers until one of them goes up.
  private var chordKey: Int?, chordModifiers: UInt64?
  private var commands: [DictationCommand] = []

  public init(hotkey: Hotkey) { self.hotkey = hotkey }

  /// Another hotkey, once the current one is up and nothing is recorded or written.
  public mutating func use(_ hotkey: Hotkey) {
    next = hotkey
    changeHotkey()
  }

  private mutating func changeHotkey() {
    guard let next, dictation == .none, case .up = key else { return }
    (hotkey, self.next) = (next, nil)
  }

  /// Whether the front app must not get this event, and what the recorder has to do. `isPaused`: Settings is recording a new
  /// shortcut, so the hotkey starts nothing.
  public mutating func handle(_ event: KeyEvent, isPaused: @autoclosure () -> Bool = false) -> (isKept: Bool, commands: [DictationCommand]) {
    settle(at: event.at)
    let isKept = read(event, isPaused: isPaused)
    return (isKept, takeCommands())
  }

  /// When `advance` has something to do, if no key comes first.
  public var deadline: Double? {
    if case .opening = dictation, case .down(let pressed) = key { return pressed + Self.hold }
    return undoUntil
  }

  public mutating func advance(to now: Double) -> [DictationCommand] {
    settle(at: now)
    return takeCommands()
  }

  /// Undo from the pill or the menu.
  public mutating func undo(at now: Double) -> [DictationCommand] {
    settle(at: now)
    dropPress()
    takeBack()
    return takeCommands()
  }

  /// The wake phrase was said: a hands-free dictation starts, unless one goes on.
  public mutating func wake(at now: Double) -> [DictationCommand] {
    settle(at: now)
    guard dictation == .none else { return takeCommands() }
    id += 1
    (dictation, undoUntil) = (.handsFree, nil)
    commands.append(.wake(id))
    return takeCommands()
  }

  /// Nobody has spoken for a while in dictation `id`, which is hands-free: that ends it as the hotkey does.
  public mutating func fallSilent(_ id: Int, at now: Double) -> [DictationCommand] {
    settle(at: now)
    if id == self.id, dictation == .handsFree {
      dictation = .processing
      commands.append(.stop)
    }
    return takeCommands()
  }

  /// Dictation `id` is over: its text is about to be pasted, there was none, or the microphone did not open. False where it
  /// was over already, cancelled with Esc: then nothing may be pasted.
  public mutating func end(_ id: Int) -> Bool {
    guard id == self.id, dictation != .none else { return false }
    dictation = .none
    changeHotkey()
    return true
  }

  /// Whether the hotkey is down as far as is known here, and letting go of it would still mean something.
  public var isHeld: Bool { if case .down = key { true } else { false } }

  /// Whether the keys as macOS has them say the hotkey is up. While it is held that may be wrong: a key another app posts
  /// beside it can make macOS forget it.
  public func isUp(flags: UInt64, isDown: (Int) -> Bool) -> Bool {
    switch hotkey {
    case .modifier(let name): !Modifier.named[name]!.isDown(in: flags)
    case .chord(_, let code, let modifiers): flags & modifiers != modifiers || !isDown(code)
    }
  }

  /// Takes the keys as they are now, where a release was missed: a hold would never end without it.
  public mutating func catchUp(flags: UInt64, isDown: (Int) -> Bool, at now: Double) -> [DictationCommand] {
    settle(at: now)
    switch hotkey {
    case .modifier(let name): if !Modifier.named[name]!.isDown(in: flags) { release(at: now) }
    case .chord:
      if let chordKey, !isDown(chordKey) { self.chordKey = nil }
      if let needed = chordModifiers, chordKey == nil || flags & needed != needed { releaseChord(at: now) }
    }
    return takeCommands()
  }

  private mutating func takeCommands() -> [DictationCommand] {
    defer { commands = [] }
    changeHotkey()
    return commands
  }

  // MARK: which key it is

  private mutating func read(_ event: KeyEvent, isPaused: () -> Bool) -> Bool {
    if readChord(event, isPaused: isPaused) { return true }
    switch (event.kind, event.code) {
    case (.modifier, _):
      guard let modifier = Modifier.coded[event.code] else {  // Caps Lock
        dropPress()
        return false
      }
      let isDown = modifier.isDown(in: event.flags)
      if hotkey == .modifier(modifier.name) {
        if !isDown { release(at: event.at) } else if isPaused() { key = .spent } else { press(at: event.at) }
      } else if isDown {
        dropPress()
      }
      return false
    case (.up, 53):
      defer { escapeIsKept = false }
      return escapeIsKept
    case (.up, 6):
      defer { undoIsKept = false }
      return undoIsKept
    case (.up, _): return false
    case (.down, 53):
      // only its repeats follow an earlier press: that one's release may have been missed
      if !event.isRepeat { escapeIsKept = escape(at: event.at) }
      return escapeIsKept
    case (.down, let code):
      dropPress()
      guard code == 6 else { return false }
      if !event.isRepeat { undoIsKept = event.flags & Hotkey.allModifiers == Modifier.command && takeBack() }
      return undoIsKept
    }
  }

  /// A hotkey such as ctrl+m. Only its own key is kept from the front app, up to its release, whatever its modifiers do.
  private mutating func readChord(_ event: KeyEvent, isPaused: () -> Bool) -> Bool {
    switch event.kind {
    case .modifier:
      if let needed = chordModifiers, event.flags & needed != needed { releaseChord(at: event.at) }
      return false
    case .up:
      guard event.code == chordKey else { return false }
      chordKey = nil
      releaseChord(at: event.at)
      return true
    case .down:
      if event.code == chordKey {
        if event.isRepeat { return true }
        chordKey = nil  // its last release was missed
        releaseChord(at: event.at)
      }
      guard case .chord(_, let code, let modifiers) = hotkey, code == event.code, chordKey == nil, !event.isRepeat,
        event.flags & Hotkey.allModifiers == modifiers, !isPaused()
      else { return false }
      (chordKey, chordModifiers) = (code, modifiers)
      press(at: event.at)
      return true
    }
  }

  /// Once for each press: its key may come up later than its modifiers, when another hotkey is already held.
  private mutating func releaseChord(at now: Double) {
    guard chordModifiers != nil else { return }
    chordModifiers = nil
    release(at: now)
  }

  // MARK: what it means

  /// What time alone has changed by `now`, before anything else is looked at: a key held long enough is a dictation however
  /// late its timer runs.
  private mutating func settle(at now: Double) {
    if dictation == .opening {
      guard case .down(let pressed) = key, now - pressed >= Self.hold else { return }
      (dictation, undoUntil) = (.held, nil)
      commands.append(.show)
    } else if let end = undoUntil, now >= end {
      undoUntil = nil
      commands.append(.forget)
    }
  }

  private mutating func press(at now: Double) {
    presses += 1
    switch dictation {
    case .opening, .held: return  // its release was missed: the next one ends it
    case .handsFree, .processing: break  // letting go stops it; or nothing starts until the last one is written
    case .none:
      id += 1
      dictation = .opening
      commands.append(.open(id))
    }
    key = .down(at: now)
  }

  private mutating func release(at now: Double) {
    defer { key = .up }
    guard case .down(let pressed) = key else { return }
    if dictation == .held || dictation == .handsFree {
      dictation = .processing
      commands.append(.stop)
    } else if now - pressed >= Self.hold {
      // held while the last dictation was still being written, or its microphone did not open
    } else if now - lastTap >= Self.doubleTap {
      lastTap = now
      if dictation == .opening {
        dictation = .none
        commands.append(.drop(isTap: true))
      }
    } else {
      lastTap = -.infinity
      if dictation == .processing { return }
      if dictation == .none { id += 1 }  // the microphone did not open: once more
      (dictation, undoUntil) = (.handsFree, nil)
      commands.append(.handsFree(id))
    }
  }

  /// Another key while a modifier is the hotkey: with it that is a shortcut, neither a dictation nor a tap.
  private mutating func dropPress() {
    guard case .modifier = hotkey, case .down = key, dictation != .held, dictation != .handsFree else { return }
    key = .spent
    if dictation == .opening {
      dictation = .none
      commands.append(.drop(isTap: false))
    }
  }

  /// True where Esc was for v2t.
  private mutating func escape(at now: Double) -> Bool {
    if dictation != .processing { dropPress() }
    guard dictation != .none else { return false }
    if case .down = key { key = .spent }
    (dictation, lastTap, undoUntil) = (.none, -.infinity, now + Self.undoWindow)
    commands.append(.cancel)
    return true
  }

  @discardableResult private mutating func takeBack() -> Bool {
    guard undoUntil != nil, dictation == .none else { return false }
    id += 1
    (dictation, undoUntil) = (.handsFree, nil)
    commands.append(.undo(id))
    return true
  }
}

/// A modifier key: which one of the two on the keyboard, and the flags that say it is down.
private struct Modifier {
  let name: String, flag: UInt64, own: UInt64, both: UInt64

  /// `flag` is set while either of the two is down; the flags of each one, where the keyboard gives them, say which.
  func isDown(in flags: UInt64) -> Bool { flags & flag != 0 && (flags & both == 0 || flags & own != 0) }

  static let command: UInt64 = 1 << 20
  /// Carbon's key codes, and IOKit's flags for the left and the right key (NX_DEVICELCMDKEYMASK, …).
  static let coded: [Int: Modifier] = [
    63: Modifier(name: "fn", flag: 1 << 23, own: 0, both: 0),
    55: Modifier(name: "cmd_l", flag: command, own: 0x08, both: 0x18),
    54: Modifier(name: "cmd_r", flag: command, own: 0x10, both: 0x18),
    58: Modifier(name: "alt_l", flag: 1 << 19, own: 0x20, both: 0x60),
    61: Modifier(name: "alt_r", flag: 1 << 19, own: 0x40, both: 0x60),
    59: Modifier(name: "ctrl_l", flag: 1 << 18, own: 0x01, both: 0x2001),
    62: Modifier(name: "ctrl_r", flag: 1 << 18, own: 0x2000, both: 0x2001),
    56: Modifier(name: "shift_l", flag: 1 << 17, own: 0x02, both: 0x06),
    60: Modifier(name: "shift_r", flag: 1 << 17, own: 0x04, both: 0x06),
  ]
  static let named = Dictionary(uniqueKeysWithValues: coded.values.map { ($0.name, $0) })
}
