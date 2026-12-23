import Foundation

/// The last few dictations' audio, so that one that came out cut or wrong can be transcribed again: a WAV each in
/// run/recordings, and the newest as run/last-recording.wav too. v2t's Python keeps and finds the same files.
public struct Recordings: Sendable {
  let folder: StoreFolder
  public var kept: URL { folder.run.appendingPathComponent("recordings", isDirectory: true) }
  public var last: URL { folder.run.appendingPathComponent("last-recording.wav") }

  public init(in folder: StoreFolder) { self.folder = folder }

  /// Keeps a recording of 16 kHz samples made at `date`, and of the others only the newest: `count` with it. With 0 it keeps
  /// none, and deletes those there are.
  public func keep(_ samples: [Float], from date: Date, count: Int) throws -> URL? {
    guard count > 0 else {
      deleteAll()
      return nil
    }
    try folder.makePrivate(folder.run)
    try folder.makePrivate(kept)
    let time = Self.stamp(date)
    // after every other of that second, one since deleted too: its number is never used again
    let number = 1 + (all().map(Name.init).filter { $0.time == time && !$0.isRow }.map(\.number).max() ?? 0)
    let file = kept.appendingPathComponent(number == 1 ? "\(time).wav" : "\(time)_\(number).wav")
    try folder.write(Self.wav(samples), to: file)
    for old in all().filter({ $0.lastPathComponent != file.lastPathComponent }).dropLast(count - 1) { try? FileManager.default.removeItem(at: old) }

    // the same file under a second name, put in place of the last one at once
    let new = folder.run.appendingPathComponent("last-recording.wav.tmp")
    try? FileManager.default.removeItem(at: new)
    try FileManager.default.linkItem(at: file, to: new)
    guard rename(new.path, last.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return file
  }

  /// Names a kept recording after its history row, by which it is found again.
  public func name(_ file: URL, after row: Int64) throws {
    let name = "\(Name(file).time)-\(row).wav"
    try FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent(name))
  }

  /// The audio of the dictation in a history row, made at `date`: another's could have that number, in a history begun anew.
  public func file(of row: Int64, from date: Date) -> URL? {
    let file = kept.appendingPathComponent("\(Self.stamp(date))-\(row).wav")
    return FileManager.default.fileExists(atPath: file.path) ? file : nil
  }

  private func deleteAll() {
    for file in all() + [last] { try? FileManager.default.removeItem(at: file) }
    rmdir(kept.path)  // unless something else is in it
  }

  /// Oldest first.
  func all() -> [URL] {
    let files = (try? FileManager.default.contentsOfDirectory(at: kept, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == "wav" }.sorted { Name($0) < Name($1) }
  }

  /// `2026-12-06T18-09-36Z`, the history's time as a file can be called.
  static func stamp(_ date: Date) -> String {
    ISO8601DateFormatter().string(from: date).replacingOccurrences(of: ":", with: "-")
  }

  /// 16-bit, 16 kHz, one channel. Louder than full scale is cut off, not wrapped around into a click (#312).
  static func wav(_ samples: [Float]) -> Data {
    var data = Data(capacity: 44 + samples.count * 2)
    func add(_ text: String) { data.append(contentsOf: text.utf8) }
    func add(_ number: some FixedWidthInteger) { withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) } }
    let bytes = UInt32(samples.count * 2)
    add("RIFF")
    add(36 + bytes)
    add("WAVEfmt ")
    add(UInt32(16))
    for number: UInt16 in [1, 1] { add(number) }  // whole numbers, one channel
    for number: UInt32 in [16_000, 32_000] { add(number) }  // samples and bytes in a second
    for number: UInt16 in [2, 16] { add(number) }  // bytes and bits in a sample
    add("data")
    add(bytes)
    for sample in samples { add(Int16(max(-1, min(1, sample)) * 32767)) }
    return data
  }
}

/// What a recording's name says: its time, and its history row (`…Z-12.wav`), or before it has one, its number among
/// those of the same second (`…Z.wav`, `…Z_2.wav`).
private struct Name: Comparable {
  let time: String, isRow: Bool, number: Int

  init(_ file: URL) {
    let name = file.deletingPathExtension().lastPathComponent
    let end = name.firstIndex(of: "Z").map(name.index(after:)) ?? name.endIndex
    (time, isRow, number) = (String(name[..<end]), name[end...].hasPrefix("-"), Int(name[end...].dropFirst()) ?? 1)
  }

  static func < (a: Name, b: Name) -> Bool {
    (a.time, a.isRow ? 1 : 0, a.number) < (b.time, b.isRow ? 1 : 0, b.number)
  }
}
