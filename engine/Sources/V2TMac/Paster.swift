import AppKit
import V2TStore

/// Pastes text at the cursor with Cmd+V and brings the clipboard it replaced back, whatever was on it (`_paste` in
/// v2t/app.py).
public final class Paster: @unchecked Sendable {  // what changes is touched on `queue` only
  public struct Failure: Error, CustomStringConvertible { public let description: String }

  private struct Replaced {
    let items: [[(NSPasteboard.PasteboardType, Data)]], change: Int, lease: Lease?, until: DispatchTime
  }
  private let queue = DispatchQueue(label: "v2t.clipboard", qos: .userInteractive)
  private let clipboard: NSPasteboard, lock: URL, front: @Sendable () -> pid_t?, press: @Sendable () -> Void
  /// An app reads the clipboard only when it gets to the Cmd+V, which took up to 1.7 s on a busy Mac (#276). The next paste
  /// does not wait for that, as in Python: every quick second dictation would be late for the sake of a rare slow app.
  private let restoreAfter: Double
  private var replaced: Replaced?

  /// `lock`: held for as long as the clipboard is v2t's, since the Mac app pastes from its menu too (#225).
  init(
    _ clipboard: NSPasteboard, lock: URL, restoreAfter: Double = 2, front: @escaping @Sendable () -> pid_t? = Paster.frontApp,
    press: @escaping @Sendable () -> Void = Paster.pressCommandV
  ) {
    (self.clipboard, self.lock, self.restoreAfter, self.front, self.press) = (clipboard, lock, restoreAfter, front, press)
  }

  /// `isWanted` is asked when nothing is left to wait for; on false nothing is pasted.
  func paste(_ text: String, isWanted: @escaping @Sendable () -> Bool) async throws {
    let target = front()
    try await withCheckedThrowingContinuation { done in
      queue.async { done.resume(with: Result { try self.pasteNow(text, into: target, isWanted) }) }
    }
  }

  /// Before the engine ends: lets the last paste's app take it, then brings the clipboard back.
  func settle() {
    queue.sync {
      guard let replaced else { return }
      let now = DispatchTime.now().uptimeNanoseconds, end = replaced.until.uptimeNanoseconds
      if end > now { usleep(useconds_t((end - now) / 1000)) }
      restore()
    }
  }

  private func pasteNow(_ text: String, into target: pid_t?, _ isWanted: @Sendable () -> Bool) throws {
    restore()  // an earlier paste's first, so that it is what gets saved
    let lease = Lease(lock), turn = lease?.take(within: restoreAfter + 1) ?? .free
    if turn == .never { throw Failure(description: "clipboard lease timed out") }
    if turn == .waited, target != nil, front() != target {
      throw Failure(description: "destination app changed while waiting for clipboard")
    }
    let items = try contents()
    guard isWanted() else { return }
    clipboard.prepareForNewContents(with: .currentHostOnly)
    clipboard.setString("", forType: .passingThrough)  // first: a manager may look at any moment
    let isWritten = clipboard.setString(text, forType: .string), until = DispatchTime.now() + restoreAfter
    let change = clipboard.changeCount
    replaced = Replaced(items: items, change: change, lease: lease, until: until)
    guard isWritten else {
      restore()
      throw Failure(description: "could not write to the clipboard")
    }
    press()
    queue.asyncAfter(deadline: until) { [self] in
      if replaced?.change == change { restore() }
    }
  }

  /// Everything on the clipboard, in each form it is there.
  private func contents() throws -> [[(NSPasteboard.PasteboardType, Data)]] {
    for _ in 0..<2 {
      let change = clipboard.changeCount
      let items = (clipboard.pasteboardItems ?? []).map { item in
        item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
      }
      if clipboard.changeCount == change { return items }
    }
    throw Failure(description: "clipboard changed while preparing paste")
  }

  private func restore() {
    guard let replaced else { return }
    self.replaced = nil
    guard clipboard.changeCount == replaced.change else { return }  // something was copied since: that stays
    let isPassword = replaced.items.joined().contains { $0.0 == .concealed }
    clipboard.prepareForNewContents(with: isPassword ? .currentHostOnly : [])
    let items = replaced.items.map { forms in
      let item = NSPasteboardItem()
      for (type, data) in forms { item.setData(data, forType: type) }
      return item
    }
    if !items.isEmpty { clipboard.writeObjects(items) }
  }

  static let frontApp: @Sendable () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }

  static let pressCommandV: @Sendable () -> Void = { for event in commandV { event.post(tap: .cghidEventTap) } }
  static var commandV: [CGEvent] {
    [true, false].compactMap {
      let event = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: $0)
      event?.flags = .maskCommand
      event?.setIntegerValueField(.eventSourceUserData, value: KeyListener.ownKeys)
      return event
    }
  }
}

/// What clipboard managers go by (nspasteboard.org).
extension NSPasteboard.PasteboardType {
  /// Text they do not keep.
  static let passingThrough = Self("org.nspasteboard.TransientType")
  /// A password, which its app kept off the user's other devices.
  static let concealed = Self("org.nspasteboard.ConcealedType")
}

/// The lock on `run/clipboard.lock`, until this goes.
private final class Lease {
  enum Turn { case free, waited, never }
  private let file: Int32

  /// Nil where the file cannot be made: then there is no lock to wait for.
  init?(_ url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    file = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    if file < 0 { return nil }
  }
  deinit { close(file) }

  /// `never` where another still has it after `seconds`.
  func take(within seconds: Double) -> Turn {
    let end = DispatchTime.now() + seconds
    var turn = Turn.free
    while flock(file, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK {
      if .now() >= end { return .never }
      turn = .waited
      usleep(25_000)
    }
    return turn
  }
}
