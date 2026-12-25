import AppKit
import V2TDictation
import V2TStore

/// Hears every key on the Mac for the hotkey, Esc and Cmd+Z, and keeps those that are v2t's from the front app (`_listener`
/// in v2t/app.py).
public final class KeyListener: HotkeySource, @unchecked Sendable {  // `lock` is held around all that changes
  /// Marks the keys v2t presses itself, as when it pastes: "v2t\0" as a number, the one Python uses.
  public static let ownKeys: Int64 = 0x7632_7400

  private let isPaused: @Sendable () -> Bool, send: @Sendable (DictationCommand) -> Void
  private let lock = NSLock(), sending = DispatchQueue(label: "v2t-keys-commands", qos: .userInteractive)
  private var keys: DictationKeys, tap: CFMachPort?
  private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
  private var timerIsFor: Double?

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
  }

  deinit { timer.cancel() }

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
    guard event.getIntegerValueField(.eventSourceUserData) != Self.ownKeys, let key = KeyEvent(type, event, at: Self.now) else {
      return false
    }
    var isKept = false
    change {
      let answer = $0.handle(key, isPaused: isPaused())
      isKept = answer.isKept
      return answer.commands
    }
    return isKept
  }

  private func turnOn() {
    let hardware = CGEventSourceStateID.hidSystemState
    change {
      $0.catchUp(
        flags: CGEventSource.flagsState(hardware).rawValue,
        isDown: { CGEventSource.keyState(hardware, key: CGKeyCode($0)) }, at: Self.now)
    }
    if let tap = lock.withLock({ tap }) { CGEvent.tapEnable(tap: tap, enable: true) }
  }

  private func change(_ work: (inout DictationKeys) -> [DictationCommand]) {
    lock.withLock {
      let commands = work(&keys)
      if !commands.isEmpty { sending.async { [send] in commands.forEach(send) } }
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
