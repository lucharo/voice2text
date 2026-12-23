import Foundation

#if canImport(Glibc)
  import Glibc
  private let datagrams = Int32(SOCK_DGRAM.rawValue)
#else
  private let datagrams = SOCK_DGRAM
#endif

/// What the running engine says it does: in run/status.json for whoever looks, and at once to the Mac app, which listens
/// on run/live.sock for its pill. Nobody listening is normal.
public final class LiveStatus: Sendable {
  private let folder: StoreFolder, out = socket(AF_UNIX, datagrams, 0)
  private var file: URL { Self.file(in: folder) }
  private static func file(in folder: StoreFolder) -> URL { folder.run.appendingPathComponent("status.json") }

  public init(in folder: StoreFolder) { self.folder = folder }

  deinit { close(out) }

  public func publish(_ status: [String: JSONValue]) throws {
    let json = try JSONValue.object(status).json()
    defer { send(json) }  // last: the app reads the file when it hears this
    try folder.makePrivate(folder.run)
    try folder.write(Data(json.utf8), to: file)
  }

  /// What the engine that runs says, nil where none does. What one that has gone left behind is deleted.
  public static func read(in folder: StoreFolder) -> [String: JSONValue]? {
    guard let text = try? String(contentsOf: file(in: folder), encoding: .utf8) else { return nil }
    if case .object(let status)? = JSONValue(json: text), case .int(let pid)? = status["pid"],
      RunLock.holder(in: folder).map(Int64.init) == pid
    {
      return status
    }
    clearOld(in: folder)
    return nil
  }

  /// Deletes what an engine that has gone left behind.
  public static func clearOld(in folder: StoreFolder) {
    RunLock.whileFree(in: folder) { try? FileManager.default.removeItem(at: file(in: folder)) }
  }

  /// How loud it is now, for the pill's waveform: the RMS, of full scale 1.
  public func level(_ level: Float) { send(#"{"level":\#(level)}"#) }

  /// The engine has stopped.
  public func clear() { try? FileManager.default.removeItem(at: file) }

  private func send(_ json: String) {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = folder.run.appendingPathComponent("live.sock").path.utf8
    // one more, for the zero at its end
    guard path.count < MemoryLayout.size(ofValue: address.sun_path) else { return }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
    _ = withUnsafePointer(to: address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        sendto(out, json, json.utf8.count, Int32(MSG_DONTWAIT), $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
  }
}
