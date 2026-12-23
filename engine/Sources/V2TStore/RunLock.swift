import Foundation

/// Held by the one engine that runs, Python's or this one, for as long as this lives. The Mac app and `v2t stop` read whose
/// it is.
public final class RunLock: Sendable {
  private let file: Int32

  /// Nil where another engine runs.
  public init?(in folder: StoreFolder) throws {
    try folder.makePrivate(folder.run)
    let file = open(folder.run.appendingPathComponent("v2t.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
      close(file)
      return nil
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
}
