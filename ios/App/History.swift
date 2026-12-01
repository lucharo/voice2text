import Foundation
import UIKit

/// One finished dictation, kept on the device only.
struct Dictation: Codable, Equatable, Identifiable, Sendable {
  var id = UUID()
  var text: String
  /// What the recogniser heard, kept when cleanup or the dictionary changed it.
  var heard: String? = nil
  var date: Date
  var language: String
  /// How long it took, kept since #123; nil for dictations saved before that.
  var timings: DictationTimings? = nil
}

/// How long one dictation took after Done, in seconds (#123).
struct DictationTimings: Codable, Equatable, Sendable {
  /// Length of the recording.
  var audio: Double
  /// From Done to the transcript (only the last piece, when the rest was transcribed while talking).
  var speech: Double
  /// Apple Intelligence's cleanup; nil when cleanup did not run.
  var cleanup: Double?
  /// From Done to the text being sent to the keyboard, dictionary included.
  var total: Double
  /// Pieces transcribed while recording (#112).
  var piecesWhileRecording: Int = 0
  /// Segments cleaned while recording and kept; nil when cleanup did not run, or before cleanup while recording.
  var cleanedWhileRecording: Int? = nil

  /// One line for the dictation log: "Ready in 1.4 s · speech 0.1 s, cleanup 1.2 s · 45 s spoken".
  var summary: String {
    func s(_ x: Double) -> String { "\(Self.number(x)) s" }
    var parts = ["speech \(s(speech))"]
    if let cleanup { parts.append("cleanup \(s(cleanup))") }
    return "Ready in \(s(total)) · \(parts.joined(separator: ", ")) · \(s(audio)) spoken"
  }

  /// "0.1", "45": a tenth of a second under 10 s, whole seconds above.
  static func number(_ x: Double) -> String { x < 10 ? String(format: "%.1f", x) : String(format: "%.0f", x) }
}

/// One figure on a History card: its SF Symbol, what it shows, and what VoiceOver reads instead.
struct DictationStat: Equatable, Sendable {
  var symbol: String
  var text: String
  var spoken: String
}

extension Dictation {
  /// The History card's figures: the words, then speech, cleanup (when it ran) and spoken time when the dictation
  /// has timings; one saved before timings has its words only.
  var stats: [DictationStat] {
    let words = text.split(whereSeparator: \.isWhitespace).count
    let w = words == 1 ? "1 word" : "\(words) words"
    var out = [DictationStat(symbol: "text.alignleft", text: w, spoken: w)]
    guard let t = timings else { return out }
    func n(_ x: Double) -> String { DictationTimings.number(x) }
    out.append(DictationStat(symbol: "waveform", text: "\(n(t.speech)) s", spoken: "speech \(n(t.speech)) seconds"))
    if let c = t.cleanup { out.append(DictationStat(symbol: "sparkles", text: "\(n(c)) s", spoken: "cleanup \(n(c)) seconds")) }
    out.append(DictationStat(symbol: "mic", text: "\(n(t.audio)) s", spoken: "\(n(t.audio)) seconds spoken"))
    return out
  }
}

/// Past dictations, newest first, saved as one JSON file. A missing file or one that does not decode starts an
/// empty history rather than failing the launch; one that does not decode is kept beside it for inspection.
///
/// The file is written with complete file protection, so iOS keeps it unreadable while the device is locked, and
/// iCloud's silent push can launch the app then (ICloudSync). A file that exists but cannot be read yet is not an
/// empty history: it is read again when protected data becomes available, and nothing is saved over it before.
@MainActor final class History: ObservableObject {
  @Published private(set) var items: [Dictation] = []
  let file: URL
  /// False while the file exists but could not be read.
  private(set) var loaded = false
  private var unlockObserver: NSObjectProtocol?

  init(file: URL = History.defaultFile) {
    self.file = file
    load()
    unlockObserver = NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.load() }
    }
  }

  /// Reads the file, unless it was read already.
  func load() {
    guard !loaded else { return }
    guard FileManager.default.fileExists(atPath: file.path) else { loaded = true; return }
    guard let data = try? Data(contentsOf: file) else { return }  // locked: tried again on unlock and before a save
    loaded = true
    do {
      items = try JSONDecoder.v2t.decode([Dictation].self, from: data)
    } catch {
      try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable"))
    }
  }

  func add(_ d: Dictation) throws {
    try loadBeforeSaving()
    items.insert(d, at: 0)
    try save()
  }

  func delete(_ id: Dictation.ID) throws {
    try loadBeforeSaving()
    items.removeAll { $0.id == id }
    try save()
  }

  /// A save writes the whole list, so it waits until the list on disk has been read.
  private func loadBeforeSaving() throws {
    load()
    guard loaded else { throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: file.path]) }
  }

  /// Deletes every dictation and the file that held them.
  func clear() throws {
    // the files first: if one cannot be removed, the list stays as it is on disk and Clear can be tried again
    for f in files where FileManager.default.fileExists(atPath: f.path) { try FileManager.default.removeItem(at: f) }
    items = []
    objectWillChange.send()  // Storage re-reads bytes and hasFiles
  }

  /// The history file and, if it once failed to decode, the copy kept beside it: both hold dictation text.
  private var files: [URL] { [file, file.appendingPathExtension("unreadable")] }

  /// Something to clear: dictations, or an unreadable earlier history still on disk.
  var hasFiles: Bool { !items.isEmpty || files.contains { FileManager.default.fileExists(atPath: $0.path) } }

  /// The bytes the history files take; dictations are kept as text only, never audio.
  var bytes: Int64 {
    files.reduce(0) { total, f in
      let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
      return total + Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0)
    }
  }

  private func save() throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder.v2t.encode(items).write(to: file, options: [.atomic, .completeFileProtection])
  }

  static var defaultFile: URL {
    URL.applicationSupportDirectory.appending(path: "history.json")
  }
}

extension JSONEncoder {
  static let v2t: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
}

extension JSONDecoder {
  static let v2t: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}
