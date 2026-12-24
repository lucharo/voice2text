import Foundation

/// The audio of a dictation still under way, saved as it grows: a crash or a power cut then costs its last few seconds, not
/// all of it (#452).
///
/// One 16-bit, 16 kHz WAV each in run/unfinished, for this user only and out of backups, gone as soon as its text is made or
/// the dictation is dropped. What is there when v2t starts was cut off, and is turned into text then: it stays until that
/// text is in the history, but its name counts the tries (`…~1.wav`), so that one that crashes v2t cannot do so at every
/// start. v2t's Python keeps and finds the same files (v2t/unfinished.py).
public final class Unfinished: @unchecked Sendable {  // what changes is touched on `queue` only
  /// Seconds between two saves.
  public static let pause = 3.0

  private let folder: StoreFolder, file: URL, queue = DispatchQueue(label: "v2t.unfinished", qos: .utility)
  private var count = 0, isRemoved = false, hasFailed = false

  public init(in folder: StoreFolder, from date: Date = Date()) {
    self.folder = folder
    file = folder.unfinished.appendingPathComponent("\(Recordings.stamp(date))-\(UUID().uuidString.prefix(8).lowercased()).wav")
  }

  /// Adds what `audio` holds after the samples it is given the number of. What could not be written (a full disk) is tried
  /// again with the next. `failed` hears why, once.
  public func save(_ audio: @escaping @Sendable (Int) -> [Float], failed: @escaping @Sendable (any Error) -> Void) {
    queue.async { [self] in
      let new = isRemoved ? [] : audio(count)
      guard !new.isEmpty else { return }
      do {
        try append(new)
        count += new.count
      } catch {
        if !hasFailed { failed(error) }
        hasFailed = true
      }
    }
  }

  private func append(_ samples: [Float]) throws {
    if count == 0 {
      try makeFolder()
      guard FileManager.default.createFile(atPath: file.path, contents: Recordings.wav([]), attributes: [.posixPermissions: 0o600])
      else { throw CocoaError(.fileWriteUnknown) }
    }
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    try handle.truncate(atOffset: UInt64(Self.header + count * 2))  // what a failed try left after it
    try handle.seekToEnd()
    try handle.write(contentsOf: Recordings.wav(samples).dropFirst(Self.header))
    try handle.synchronize()
  }

  private func makeFolder() throws {
    try folder.makePrivate(folder.run)
    try folder.makePrivate(folder.unfinished)
    #if canImport(Darwin)
      var url = folder.unfinished, values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? url.setResourceValues(values)
    #endif
  }

  /// Waits for what is being saved.
  func settle() { queue.sync {} }

  /// Its text is made, or it was dropped.
  public func remove() {
    queue.sync {
      isRemoved = true
      try? FileManager.default.removeItem(at: file)
    }
  }

  // MARK: after a crash

  /// The length of what comes before the samples. The one in the file says there are none: it grows, so its size counts.
  private static let header = 44

  /// The recordings a crash cut off, oldest first. Ask before anything is recorded.
  public static func left(in folder: StoreFolder) -> [URL] {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder.unfinished, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  /// How often one is tried.
  private static let tries = 2

  /// The recording under the name of its next try. Nil where it has had its last: it is gone then.
  public static func nextTry(_ file: URL) throws -> URL? {
    let (name, tried) = parts(file)
    guard tried < tries else {
      try FileManager.default.removeItem(at: file)
      return nil
    }
    return try move(file, to: "\(name)~\(tried + 1).wav")
  }

  /// That try did not count: nothing crashed, but its text could not be written.
  public static func putBack(_ file: URL) throws { _ = try move(file, to: "\(parts(file).name).wav") }

  private static func parts(_ file: URL) -> (name: Substring, tried: Int) {
    let parts = file.deletingPathExtension().lastPathComponent.split(separator: "~")
    return (parts.first ?? "", parts.count > 1 ? Int(parts[1]) ?? 0 : 0)
  }
  private static func move(_ file: URL, to name: String) throws -> URL {
    let new = file.deletingLastPathComponent().appendingPathComponent(name)
    try FileManager.default.moveItem(at: file, to: new)
    return new
  }

  /// The samples, 16,000 a second. Nil where it is no such recording.
  public static func read(_ file: URL) throws -> [Float]? {
    let data = [UInt8](try Data(contentsOf: file))
    guard data.starts(with: Recordings.wav([])) else { return nil }
    return stride(from: header, to: data.count - 1, by: 2).map {
      Float(Int16(bitPattern: UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8)) / 32767
    }
  }

  /// When it was made.
  public static func date(of file: URL) -> Date? {
    var time = Array(file.lastPathComponent.prefix(20))  // 2026-12-06T18-09-36Z
    guard time.count == 20 else { return nil }
    (time[13], time[16]) = (":", ":")
    return ISO8601DateFormatter().date(from: String(time))
  }
}
