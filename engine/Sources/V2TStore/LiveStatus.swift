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
  private var file: URL { folder.run.appendingPathComponent("status.json") }

  public init(in folder: StoreFolder) { self.folder = folder }

  deinit { close(out) }

  public func publish(_ status: [String: JSONValue]) throws {
    let json = try JSONValue.object(status).json()
    defer { send(json) }  // last: the app reads the file when it hears this
    try folder.makePrivate(folder.run)
    try folder.write(Data(json.utf8), to: file)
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
