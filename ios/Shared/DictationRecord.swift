import Foundation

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
  /// The recording's file in `UnfinishedAudio` while the dictation is not transcribed yet (#273): its text is empty
  /// until the app transcribes it. Nil once finished.
  var audio: String? = nil

  var isUnfinished: Bool { audio != nil }

  /// Of two entries with the same id, the one to keep: a finished one replaces the unfinished one it was made from.
  static func newer(_ a: Dictation, _ b: Dictation) -> Dictation { a.isUnfinished && !b.isUnfinished ? b : a }
}

/// How long one dictation took after Done, in seconds (#123).
struct DictationTimings: Codable, Equatable, Sendable {
  /// Length of the recording.
  var audio: Double
  /// From the start of the final decode to the transcript, excluding the model load. Older records include it.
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

extension JSONEncoder {
  static let v2t: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
}

extension JSONDecoder {
  static let v2t: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}

/// Dictations the keyboard finished on its own (#243), waiting in the App Group for the app to add them to History,
/// which lives in the app's own container. One JSON object per line. The app reads them, saves History, and only then
/// removes the ones it saved, so a failed save or a quit in between loses none; History skips ids it already has.
enum KeyboardDictationInbox {
  static var file: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Settings.group)?.appending(path: "keyboard-dictations.jsonl")
  }

  /// Posted after a dictation is appended, so an app already in front adds it to History at once.
  static let kept = "es.luischav.v2t.dictation.kept"

  /// Appends one dictation, under a file coordinator so the app never reads half of it; `announce` tells an app in front.
  /// False when it was not written (a full disk): a caller holding the recording must keep it.
  @discardableResult
  static func append(_ d: Dictation, to url: URL? = file, announce: Bool = true) -> Bool {
    guard let url, var line = try? JSONEncoder.v2t.encode(d) else { return false }
    line.append(0x0A)
    var error: NSError?, written = false
    NSFileCoordinator().coordinate(writingItemAt: url, options: .forMerging, error: &error) { u in
      do {
        if let h = try? FileHandle(forWritingTo: u) {
          defer { try? h.close() }
          try h.seekToEnd()
          try h.write(contentsOf: line)
        } else {
          try line.write(to: u, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        written = true
      } catch {}
    }
    if written, announce { DictationChannel.post(kept) }
    return written && error == nil
  }

  /// Every dictation waiting, oldest first, one per id (a finished one over the unfinished one it replaces); the inbox is
  /// left as it is. A line that does not decode is skipped.
  static func read(from url: URL? = file) -> [Dictation] {
    guard let url else { return [] }
    var out: [Dictation] = []
    var error: NSError?
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { u in
      guard let data = try? Data(contentsOf: u) else { return }
      out = Self.decode(data)
    }
    return out
  }

  /// Removes the dictations with these ids, keeping any the keyboard appended since they were read.
  static func remove(_ ids: Set<UUID>, from url: URL? = file) {
    guard let url, !ids.isEmpty else { return }
    var error: NSError?
    NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { u in
      guard let data = try? Data(contentsOf: u) else { return }
      let lines = data.split(separator: 0x0A).filter { line in
        guard let d = try? JSONDecoder.v2t.decode(Dictation.self, from: Data(line)) else { return false }
        return !ids.contains(d.id)
      }
      if lines.isEmpty {
        try? FileManager.default.removeItem(at: u)
      } else {
        var out = Data(lines.joined(separator: [0x0A])); out.append(0x0A)
        try? out.write(to: u, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      }
    }
  }

  /// Removes the dictations History took, and any unfinished entry a taken finished one replaces, keeping every other
  /// line: a finished entry the keyboard appended after the read stays for the next take (#273).
  static func acknowledge(_ taken: [Dictation], in url: URL? = file) {
    guard let url, !taken.isEmpty else { return }
    let byId = Dictionary(taken.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    var error: NSError?
    NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { u in
      guard let data = try? Data(contentsOf: u) else { return }
      let lines = data.split(separator: 0x0A).filter { line in
        guard let d = try? JSONDecoder.v2t.decode(Dictation.self, from: Data(line)) else { return false }
        guard let t = byId[d.id] else { return true }
        return !(t == d || (d.isUnfinished && !t.isUnfinished))
      }
      if lines.isEmpty {
        try? FileManager.default.removeItem(at: u)
      } else {
        var out = Data(lines.joined(separator: [0x0A])); out.append(0x0A)
        try? out.write(to: u, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      }
    }
  }

  /// Deletes every waiting dictation (Clear History).
  static func clear(_ url: URL? = file) throws {
    guard let url else { return }
    var error: NSError?, removeError: Error?
    NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { u in
      guard FileManager.default.fileExists(atPath: u.path) else { return }
      do { try FileManager.default.removeItem(at: u) } catch { removeError = error }
    }
    if let e = error ?? removeError { throw e }
  }

  static func decode(_ data: Data) -> [Dictation] {
    var out: [Dictation] = [], at: [UUID: Int] = [:]
    for line in data.split(separator: 0x0A) {
      guard let d = try? JSONDecoder.v2t.decode(Dictation.self, from: Data(line)) else { continue }
      if let i = at[d.id] { out[i] = Dictation.newer(out[i], d) } else { at[d.id] = out.count; out.append(d) }
    }
    return out
  }
}
