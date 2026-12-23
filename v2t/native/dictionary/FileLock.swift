import Foundation

/// An exclusive flock(2) on a file made for it, as v2t's Python takes one (v2t/config.py), so the two never write over
/// each other.
enum FileLock {
  /// Runs `body` holding the lock on `file` (created readable by this user only), or just runs it without a file.
  static func held<T>(_ file: URL?, _ body: () throws -> T) throws -> T {
    guard let file else { return try body() }
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fd = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }  // closing releases the lock
    guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return try body()
  }
}
