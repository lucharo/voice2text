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

extension JSONEncoder {
  static let v2t: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
}

extension JSONDecoder {
  static let v2t: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}

/// Dictations the keyboard finished on its own (#243), waiting in the App Group for the app to add them to History,
/// which lives in the app's own container. One JSON object per line; the app takes them all when it next opens.
enum KeyboardDictationInbox {
  static var file: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Settings.group)?.appending(path: "keyboard-dictations.jsonl")
  }

  /// Appends one dictation, under a file coordinator so the app's take() never reads half of it.
  static func append(_ d: Dictation, to url: URL? = file) {
    guard let url, var line = try? JSONEncoder.v2t.encode(d) else { return }
    line.append(0x0A)
    var error: NSError?
    NSFileCoordinator().coordinate(writingItemAt: url, options: .forMerging, error: &error) { u in
      if let h = try? FileHandle(forWritingTo: u) {
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: line)
      } else {
        try? line.write(to: u, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      }
    }
  }

  /// Every dictation waiting, oldest first, and empties the inbox. A line that does not decode is dropped.
  static func take(from url: URL? = file) -> [Dictation] {
    guard let url else { return [] }
    var out: [Dictation] = []
    var error: NSError?
    NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { u in
      guard let data = try? Data(contentsOf: u) else { return }
      out = data.split(separator: 0x0A).compactMap { try? JSONDecoder.v2t.decode(Dictation.self, from: Data($0)) }
      try? FileManager.default.removeItem(at: u)
    }
    return out
  }
}
