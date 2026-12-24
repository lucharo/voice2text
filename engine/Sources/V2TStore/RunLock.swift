import Foundation

/// Held by the one engine that runs, Python's or this one, for as long as this lives. The Mac app and `v2t stop` read whose
/// it is.
public final class RunLock: Sendable {
  private let file: Int32

  /// Nil where another engine runs.
  public init?(in folder: StoreFolder) throws {
    try folder.makePrivate(folder.run)
    let file = open(Self.path(in: folder), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var tries = 25  // half a second, as whoever looks whether an engine runs holds it for an instant
    while flock(file, LOCK_EX | LOCK_NB) != 0 {
      tries -= 1
      guard tries > 0 else {
        close(file)
        return nil
      }
      usleep(20_000)
    }
    let pid = Array("\(ProcessInfo.processInfo.processIdentifier)".utf8)
    guard ftruncate(file, 0) == 0, pwrite(file, pid, pid.count, 0) == pid.count else {
      let problem = POSIXErrorCode(rawValue: errno) ?? .EIO
      close(file)  // nobody could tell who runs
      throw POSIXError(problem)
    }
    self.file = file
  }

  deinit { close(file) }

  private static func path(in folder: StoreFolder) -> String { folder.run.appendingPathComponent("v2t.lock").path }

  /// Does `work` if no engine runs. None can start before it is done.
  static func whileFree(in folder: StoreFolder, _ work: () -> Void) {
    let file = open(path(in: folder), O_RDONLY | O_CREAT | O_CLOEXEC, 0o600)  // as the first engine may be starting
    guard file >= 0 else { return }
    defer { close(file) }
    if flock(file, LOCK_SH | LOCK_NB) == 0 { work() }
  }

  /// The process number of the engine that runs, if one does.
  public static func holder(in folder: StoreFolder) -> pid_t? {
    let file = open(path(in: folder), O_RDONLY | O_CLOEXEC)
    guard file >= 0 else { return nil }
    defer { close(file) }
    guard flock(file, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK else { return nil }
    var bytes = [UInt8](repeating: 0, count: 20)
    let count = pread(file, &bytes, bytes.count, 0)
    let pid = pid_t(String(decoding: bytes.prefix(max(0, count)), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    return pid.flatMap { $0 > 1 ? $0 : nil }
  }
}
