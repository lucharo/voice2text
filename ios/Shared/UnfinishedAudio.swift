import Foundation

/// Recordings not transcribed yet (#273), one 16 kHz mono 16-bit WAV each, in the App Group so the app can transcribe
/// what the keyboard recorded. A dictation is written here while it is recorded (`SavedRecording`), so an app or a
/// keyboard that iOS ends mid-dictation loses almost nothing: its History entry is unfinished, and the app transcribes
/// it when it next opens. Each file is deleted once its text is in History. Device backups leave the folder out.
enum UnfinishedAudio {
  static let rate = 16_000

  static var directory: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Settings.group)?.appending(path: "unfinished-audio")
  }

  private static func url(_ name: String, in dir: URL?) -> URL? { dir?.appending(path: name) }

  /// `<id>.<language>.wav`: the name carries what History needs, so a recording whose entry was never written is still
  /// found (`entries`).
  static func name(id: UUID, language: String) -> String { "\(id.uuidString).\(language).wav" }

  private static func prepare(_ dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var folder = dir, values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? folder.setResourceValues(values)
  }

  /// Adds samples to a recording that holds `count` of them, making it when that is none. What an earlier try left after
  /// those is written over. The header's length stays 0: `read` goes by the file's size.
  static func append(_ samples: [Float], to name: String, after count: Int, in dir: URL?) throws {
    guard let dir else { throw CocoaError(.fileNoSuchFile) }
    let url = dir.appending(path: name)
    if count == 0 {
      try prepare(dir)
      try wav([]).write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication)
    }
    let file = try FileHandle(forWritingTo: url)
    defer { try? file.close() }
    try file.truncate(atOffset: UInt64(44 + count * 2))
    try file.write(contentsOf: pcm(samples))
  }

  /// Writes the samples as one file and returns its name, or nil when nothing could be written.
  @discardableResult
  static func write(_ samples: [Float], id: UUID, language: String, in dir: URL? = directory) -> String? {
    guard let dir else { return nil }
    let name = name(id: id, language: language)
    do {
      try prepare(dir)
      try wav(samples).write(to: dir.appending(path: name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      return name
    } catch {
      return nil
    }
  }

  /// The samples of a recording written by `write`; nil when the file is gone or is not one.
  static func read(_ name: String, in dir: URL? = directory) -> [Float]? {
    guard let url = url(name, in: dir), let data = try? Data(contentsOf: url), data.count >= 44,
          data[0..<4].elementsEqual("RIFF".utf8), data[8..<12].elementsEqual("WAVE".utf8) else { return nil }
    let pcm = data.dropFirst(44)
    var out = [Float](repeating: 0, count: pcm.count / 2)
    pcm.withUnsafeBytes { raw in
      for i in out.indices { out[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32_767 }
    }
    return out
  }

  /// The recording's length in seconds, from its file's size; nil when the file is gone.
  static func seconds(_ name: String, in dir: URL? = directory) -> Double? {
    guard let url = url(name, in: dir), let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
    return Double(max(0, size - 44)) / Double(2 * rate)
  }

  /// An unfinished entry for each recording, dated when it was written.
  static func entries(in dir: URL? = directory) -> [Dictation] {
    guard let dir, let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
    return names.compactMap { name in
      let parts = name.split(separator: ".")
      guard parts.count == 3, parts[2] == "wav", let id = UUID(uuidString: String(parts[0])) else { return nil }
      let date = (try? dir.appending(path: name).resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
      return Dictation(id: id, text: "", date: date, language: String(parts[1]), audio: name)
    }
  }

  static func remove(_ name: String, in dir: URL? = directory) {
    guard let url = url(name, in: dir) else { return }
    try? FileManager.default.removeItem(at: url)
  }

  /// Deletes every kept recording (Clear History).
  static func clear(_ dir: URL? = directory) throws {
    guard let dir, FileManager.default.fileExists(atPath: dir.path) else { return }
    try FileManager.default.removeItem(at: dir)
  }

  static func wav(_ samples: [Float]) -> Data {
    var d = Data(capacity: 44 + samples.count * 2)
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    let bytes = UInt32(samples.count * 2)
    d.append(contentsOf: "RIFF".utf8); u32(36 + bytes); d.append(contentsOf: "WAVE".utf8)
    d.append(contentsOf: "fmt ".utf8); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
    d.append(contentsOf: "data".utf8); u32(bytes)
    d.append(pcm(samples))
    return d
  }

  static func pcm(_ samples: [Float]) -> Data {
    samples.map { Int16((max(-1, min(1, $0)) * 32_767).rounded()).littleEndian }.withUnsafeBytes { Data($0) }
  }
}
