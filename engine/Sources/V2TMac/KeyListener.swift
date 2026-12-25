import AppKit
import V2TDictation
import V2TStore

/// Hears every key on the Mac for the hotkey, Esc and Cmd+Z, and keeps those that are v2t's from the front app (`_listener`
/// in v2t/app.py).
public final class KeyListener: HotkeySource, @unchecked Sendable {  // `lock` is held around all that changes
  /// Marks the keys v2t presses itself, as when it pastes: "v2t\0" as a number, the one Python uses.
  public static let ownKeys: Int64 = 0x7632_7400

  /// How often a hotkey that is held is looked at, in case macOS never tells of its release. Two looks come before
  /// `DictationKeys.hold`, so a quick tap stays one. A slower tap, up only after the first look, ends as a dictation of half
  /// a second: accepted, as it takes a missed release and still ends by itself.
  static let look = 0.2

  /// The keyboard as macOS has it, whatever this listener was given.
  struct Keyboard: Sendable {
    var flags: @Sendable () -> UInt64 = { CGEventSource.flagsState(.hidSystemState).rawValue }
    var isDown: @Sendable (Int) -> Bool = { CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0)) }
    /// How many events of a type there have been.
    var count: @Sendable (CGEventType) -> Int = { Int(CGEventSource.counterForEventType(.hidSystemState, eventType: $0)) }
  }
  var keyboard = Keyboard()  // set before the first key

  private let isPaused: @Sendable () -> Bool, send: @Sendable (DictationCommand) -> Void
  private let lock = NSLock(), sending = DispatchQueue(label: "v2t-keys-commands", qos: .userInteractive)
  private var keys: DictationKeys, tap: CFMachPort?
  private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
  private var timerIsFor: Double?
  private let lookTimer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
  private var isLooking = false
  /// How many events of each type came here, and how many `releases` had not by the time the hotkey went down.
  private var heard: [CGEventType: Int] = [:], unheardAtPress = 0
  /// The `releases` counted by the last look, where macOS had the held hotkey as up.
  private var countedWhenUp: Int?

  /// `send` gets the commands one at a time and in order, on a queue of its own: it may take its time, which macOS does not
  /// allow whoever keeps a key waiting, and may call `end`. `isPaused` is asked at a press of the hotkey,
  /// `StoreFolder.hotkeyIsPaused`.
  public init(hotkey: Hotkey, isPaused: @escaping @Sendable () -> Bool, send: @escaping @Sendable (DictationCommand) -> Void) {
    (keys, self.isPaused, self.send) = (DictationKeys(hotkey: hotkey), isPaused, send)
    timer.setEventHandler { [weak self] in
      self?.change {
        self?.timerIsFor = nil
        return $0.advance(to: Self.now)
      }
    }
    timer.activate()
    lookTimer.setEventHandler { [weak self] in self?.releaseIfMissed() }
    lookTimer.activate()
  }

  deinit {
    timer.cancel()
    lookTimer.cancel()
  }

  /// Starts hearing keys. False without the Accessibility permission.
  public func start() -> Bool {
    let types = [CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue, CGEventType.flagsChanged.rawValue, Self.mediaKey]
    let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
      eventsOfInterest: types.reduce(0) { $0 | 1 << CGEventMask($1) },
      callback: { _, type, event, listener in
        let isKept = Unmanaged<KeyListener>.fromOpaque(listener!).takeUnretainedValue().handle(type, event)
        return isKept ? nil : Unmanaged.passUnretained(event)
      }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    guard let tap else { return false }
    lock.withLock { self.tap = tap }
    let thread = Thread { [self] in  // which keeps this listener, as the callback does not
      CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, lock.withLock { self.tap }, 0), .commonModes)
      CFRunLoopRun()  // until `stop`
    }
    (thread.name, thread.qualityOfService) = ("v2t-keys", .userInteractive)
    thread.start()
    return true
  }

  public func stop() {
    if let tap = lock.withLock({ tap }) { CFMachPortInvalidate(tap) }
    sending.sync {}
  }

  /// Turns the listener back on where macOS turned it off without saying so. Call it now and then. False where it was off.
  public func keepOn() -> Bool {
    guard let tap = lock.withLock({ tap }), !CGEvent.tapIsEnabled(tap: tap) else { return true }
    turnOn()
    return false
  }

  /// Another hotkey, once nothing is recorded or written.
  public func use(_ hotkey: Hotkey) { lock.withLock { keys.use(hotkey) } }

  /// Undo from the pill or the menu.
  public func undo() { change { $0.undo(at: Self.now) } }

  public func wake() -> Bool {
    var starts = false
    change {
      let commands = $0.wake(at: Self.now)
      starts = commands.contains { if case .wake = $0 { true } else { false } }
      return commands
    }
    return starts
  }

  public func fallSilent(_ id: Int) { change { $0.fallSilent(id, at: Self.now) } }

  /// Dictation `id` is over; false where it was cancelled, and then nothing may be pasted (`DictationKeys.end`).
  public func end(_ id: Int) -> Bool { lock.withLock { keys.end(id) } }

  /// True where the front app must not get the event.
  func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      turnOn()
      return false
    }
    lock.withLock { heard[type, default: 0] += 1 }  // v2t's own too: macOS counts them
    guard event.getIntegerValueField(.eventSourceUserData) != Self.ownKeys, let key = KeyEvent(type, event, at: Self.now) else {
      return false
    }
    var isKept = false
    change {
      let (wasHeld, presses) = ($0.isHeld, $0.presses)
      let answer = $0.handle(key, isPaused: isPaused())
      isKept = answer.isKept
      if $0.presses != presses {
        // a press with no release before it: that one was missed, or this is it, read as a press
        let (counted, heard) = releases(of: $0.hotkey)
        (unheardAtPress, countedWhenUp) = (counted - heard - (wasHeld ? 1 : 0), nil)
      }
      return answer.commands
    }
    return isKept
  }

  /// How many events that may be the hotkey's release macOS has counted, and how many of them came here.
  private func releases(of hotkey: Hotkey) -> (counted: Int, heard: Int) {
    let types: [CGEventType] = if case .modifier = hotkey { [.flagsChanged] } else { [.flagsChanged, .keyUp] }
    return types.reduce(into: (0, 0)) { $0 = ($0.0 + keyboard.count($1), $0.1 + heard[$1, default: 0]) }
  }

  /// Lets go of a hotkey that is up though macOS never said so: at two looks in a row macOS has it as up, and a release it
  /// had counted by the first has not come here by the second. Up alone is not enough (`DictationKeys.isUp`): it would cut
  /// the dictation short.
  private func releaseIfMissed() {
    change {
      let flags = keyboard.flags(), (counted, heard) = releases(of: $0.hotkey)
      guard $0.isHeld, $0.isUp(flags: flags, isDown: keyboard.isDown) else {
        countedWhenUp = nil
        return []
      }
      defer { countedWhenUp = counted }
      guard let countedBefore = countedWhenUp, countedBefore - heard > unheardAtPress else { return [] }
      return $0.catchUp(flags: flags, isDown: keyboard.isDown, at: Self.now)
    }
  }

  private func turnOn() {
    change { $0.catchUp(flags: keyboard.flags(), isDown: keyboard.isDown, at: Self.now) }
    if let tap = lock.withLock({ tap }) { CGEvent.tapEnable(tap: tap, enable: true) }
  }

  private func change(_ work: (inout DictationKeys) -> [DictationCommand]) {
    lock.withLock {
      let commands = work(&keys)
      if !commands.isEmpty { sending.async { [send] in commands.forEach(send) } }
      if keys.isHeld != isLooking {
        isLooking = keys.isHeld
        lookTimer.schedule(deadline: isLooking ? .now() + Self.look : .distantFuture, repeating: Self.look)
      }
      guard keys.deadline != timerIsFor else { return }
      timerIsFor = keys.deadline
      timer.schedule(deadline: timerIsFor.map { .now() + max(0, $0 - Self.now) } ?? .distantFuture)
    }
  }

  private static var now: Double { ProcessInfo.processInfo.systemUptime }
  fileprivate static let mediaKey = UInt32(NSEvent.EventType.systemDefined.rawValue)
}

extension KeyEvent {
  /// Nil where no key went down or up.
  fileprivate init?(_ type: CGEventType, _ event: CGEvent, at now: Double) {
    let kind: Kind
    switch type {
    case .keyDown: kind = .down
    case .keyUp: kind = .up
    case .flagsChanged: kind = .modifier
    default:
      // volume, brightness and the like: IOKit's NX_SUBTYPE_AUX_CONTROL_BUTTONS, with NX_KEYDOWN in the second byte
      guard type.rawValue == KeyListener.mediaKey, let media = NSEvent(cgEvent: event), media.subtype.rawValue == 8,
        media.data1 >> 8 & 0xFF == 0x0A
      else { return nil }
      self.init(.down, code: -1, at: now)
      return
    }
    self.init(
      kind, code: Int(event.getIntegerValueField(.keyboardEventKeycode)), flags: event.flags.rawValue,
      isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, at: now)
  }
}
