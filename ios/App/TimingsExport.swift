import SwiftUI
import UIKit
import UniformTypeIdentifiers
import V2TCleanup

/// History's exports. Export shares every dictation as JSON Lines. For measuring time to text on the phone (#122):
/// History's timings as CSV for `ios/tools/timings_plot.py`, and the same recent dictations cleaned three ways (off,
/// casual, thorough) and timed, to compare cleanup settings.
enum TimingsCSV {
  /// One row per dictation that has timings, oldest first; no text, so it is safe to paste anywhere.
  static func make(_ items: [Dictation]) -> String {
    var out = "date,language,audio_s,speech_s,cleanup_s,total_s,pieces_while_recording,cleaned_while_recording\n"
    let iso = ISO8601DateFormatter()
    for d in items.reversed() {
      guard let t = d.timings else { continue }
      let cleanup = t.cleanup.map { String(format: "%.3f", $0) } ?? ""
      out += "\(iso.string(from: d.date)),\(d.language),\(String(format: "%.2f", t.audio)),\(String(format: "%.3f", t.speech)),"
        + "\(cleanup),\(String(format: "%.3f", t.total)),\(t.piecesWhileRecording),\(t.cleanedWhileRecording.map(String.init) ?? "")\n"
    }
    return out
  }
}

/// Every dictation for the share sheet, as JSON Lines: one per line, oldest first, in History's own format (id,
/// date, language, the cleaned `text`, `heard` when cleanup or the dictionary changed it, `timings` when kept).
/// Unlike `TimingsCSV` it holds the dictated words, so it is only ever written for the user's own Export.
enum HistoryJSONL {
  static func make(_ items: [Dictation]) throws -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    var out = Data()
    for d in items.reversed() {
      out += try encoder.encode(d)
      out += Data("\n".utf8)
    }
    return out
  }

  static let prefix = "v2t-history-"

  static func fileName(_ now: Date) -> String {
    "\(prefix)\(now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))).jsonl"
  }

  /// Writes the export into `directory` and removes any earlier one there, so the dictated words sit in one
  /// temporary file at a time.
  static func write(_ items: [Dictation], to directory: URL, now: Date = Date()) throws -> URL {
    ExportFiles.remove(prefix, in: directory)
    let url = directory.appending(path: fileName(now))
    try make(items).write(to: url, options: [.atomic, .completeFileProtection])
    return url
  }
}

/// The share sheet reads an export from a temporary file, which iOS may keep for days. They hold what the user said or
/// typed, so each goes with the next export, with Clear, and when v2t next starts.
enum ExportFiles {
  static func remove(_ prefix: String, in directory: URL = FileManager.default.temporaryDirectory) {
    let fm = FileManager.default
    for f in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    where f.lastPathComponent.hasPrefix(prefix) && f.pathExtension == "jsonl" {
      try? fm.removeItem(at: f)
    }
  }
}

/// History's Export, built as `KeyboardLogExport` builds the log's: a temporary file the share sheet reads.
struct HistoryExport: Transferable {
  let items: [Dictation]
  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(exportedContentType: .plainText) { export in
      SentTransferredFile(try HistoryJSONL.write(export.items, to: FileManager.default.temporaryDirectory))
    }
  }
}

/// `wordEdits` off the caller's actor, as a child task, so cancelling the caller stops it too.
nonisolated func wordEditsInBackground(_ a: String, _ b: String) async -> Int { wordEdits(a, b) }

/// Word-level edit distance between two texts, case and punctuation ignored: how many words cleanup changed.
/// Quadratic in words; returns early (with a partial count) once the current task is cancelled.
func wordEdits(_ a: String, _ b: String) -> Int {
  func words(_ s: String) -> [String] {
    s.lowercased().split(whereSeparator: { $0.isWhitespace }).map { $0.filter { $0.isLetter || $0.isNumber } }.filter { !$0.isEmpty }
  }
  let x = words(a), y = words(b)
  var prev = Array(0...y.count)
  for (i, w) in x.enumerated() {
    if Task.isCancelled { break }
    var cur = [i + 1]
    for (j, v) in y.enumerated() { cur.append(min(prev[j + 1] + 1, cur[j] + 1, prev[j] + (w == v ? 0 : 1))) }
    prev = cur
  }
  return prev[y.count]
}

/// One dictation cleaned in one mode.
struct CleanupRun: Equatable, Sendable {
  /// The dictation's length, taken when it was cleaned, so a later dictation cannot shift the rows.
  var audio: Double?
  var mode: String
  var seconds: Double
  var words: Int
  var wordsChanged: Int
}

enum CleanupComparison {
  /// CSV of every run: dictation index (1 = newest), its length, the mode, seconds, words in and changed.
  static func csv(_ runs: [[CleanupRun]]) -> String {
    var out = "dictation,audio_s,mode,cleanup_s,words,words_changed\n"
    for (i, row) in runs.enumerated() {
      for r in row {
        let a = r.audio.map { String(format: "%.1f", $0) } ?? ""
        out += "\(i + 1),\(a),\(r.mode),\(String(format: "%.3f", r.seconds)),\(r.words),\(r.wordsChanged)\n"
      }
    }
    return out
  }

  /// "casual 1.18 s, 2 words changed · thorough 1.40 s, 5 words changed" from the medians of each mode.
  static func summary(_ runs: [[CleanupRun]]) -> String {
    let modes = runs.first?.map(\.mode) ?? []
    return modes.map { m in
      let rs = runs.compactMap { $0.first { $0.mode == m } }
      func median(_ v: [Double]) -> Double {
        let s = v.sorted(), n = s.count
        return n == 0 ? 0 : n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
      }
      return String(format: "%@ %.2f s, %.0f words changed", m, median(rs.map(\.seconds)), median(rs.map { Double($0.wordsChanged) }))
    }.joined(separator: " · ")
  }
}

struct TimingsToolbar: ToolbarContent {
  @EnvironmentObject var history: History
  var body: some ToolbarContent {
    let finished = history.finished
    ToolbarItem(placement: .primaryAction) {
      ShareLink(item: HistoryExport(items: finished), preview: SharePreview("v2t history")) {
        Label("Export", systemImage: "square.and.arrow.up")
      }
      .disabled(finished.isEmpty)
      .accessibilityIdentifier("v2t.history.export")
    }
    ToolbarItem(placement: .primaryAction) {
      Menu {
        Button("Copy timings (CSV)", systemImage: "doc.on.doc") { UIPasteboard.general.string = TimingsCSV.make(finished) }
          .disabled(!finished.contains { $0.timings != nil })
        NavigationLink { CompareCleanupView() } label: { Label("Compare cleanup", systemImage: "gauge.with.dots.needle.33percent") }
      } label: { Image(systemName: "stopwatch") }
        .accessibilityIdentifier("v2t.history.timings")
    }
  }
}

/// Cleans the latest dictations' heard words casually and thoroughly with the cleanup in use (Apple Intelligence, or
/// the downloaded model when picked, #343), one at a time, and
/// shows the time and words changed per mode. Off is the heard text itself (0 s, nothing changed).
struct CompareCleanupView: View {
  @EnvironmentObject var history: History
  @EnvironmentObject var dictation: DictationService
  /// Observed so the page follows the downloaded model's state (Run turns on once it is ready on a device without
  /// Apple Intelligence).
  @EnvironmentObject var localCleanup: LocalCleanupService
  @EnvironmentObject var dictionary: PersonalDictionary
  @State private var runs: [[CleanupRun]] = []
  @State private var running = false
  @State private var task: Task<Void, Never>?
  static let count = 10

  var body: some View {
    let items = Array(history.finished.prefix(Self.count))
    let cleanup = localCleanup.cleanup(for: dictation.recommendation)
    List {
      Section {
        Text("Cleans your last \(min(Self.count, items.count)) dictations two ways with \(cleanup == .localModel ? Recommendation.localCleanupName : "Apple Intelligence"), one after the other, and times each. Nothing leaves this \(dictation.recommendation.deviceName); History is not changed.")
          .font(.footnote).foregroundStyle(.secondary)
        Button(running ? "Cleaning…" : "Run") { task = Task { await run(items) } }
          .disabled(running || items.isEmpty || cleanup == .dictionaryOnly)
          .accessibilityIdentifier("v2t.compare.run")
        if cleanup == .dictionaryOnly {
          Text("Apple Intelligence is off or not available here, so there is nothing to compare.").font(.footnote)
        }
      }
      if !runs.isEmpty {
        Section("Median per dictation") {
          Text(CleanupComparison.summary(runs)).monospacedDigit()
          Button("Copy results (CSV)", systemImage: "doc.on.doc") {
            UIPasteboard.general.string = CleanupComparison.csv(runs)
          }
        }
        Section("Each dictation") {
          ForEach(Array(runs.enumerated()), id: \.offset) { i, row in
            Text(row.map { String(format: "%@ %.2f s, %d changed", $0.mode, $0.seconds, $0.wordsChanged) }.joined(separator: " · "))
              .font(.caption).monospacedDigit()
              .accessibilityLabel("Dictation \(i + 1)")
              .accessibilityValue(row.map { "\($0.mode), \(String(format: "%.1f", $0.seconds)) seconds, \($0.wordsChanged) words changed" }.joined(separator: "; "))
          }
        }
      }
    }
    .navigationTitle("Compare cleanup")
    .onDisappear { task?.cancel() }  // leaving stops the batch, so a second Run never competes with it
  }

  private func run(_ items: [Dictation]) async {
    running = true
    runs = []
    let cleaner = Cleaner(kind: dictation.cleanup), terms = dictionary.terms
    defer { running = false }
    for d in items {
      if Task.isCancelled { return }
      let heard = d.heard ?? d.text
      var row: [CleanupRun] = []
      for mode in [CleanupMode.casual, .strict] {
        let t0 = ContinuousClock.now
        let out = await cleaner.clean(heard, terms: terms, mode: mode)
        let seconds = (ContinuousClock.now - t0).seconds
        if Task.isCancelled { return }
        // quadratic in words: off the main actor, so a long dictation cannot stall the app
        let changed = await wordEditsInBackground(heard, out)
        if Task.isCancelled { return }  // a count cut short by cancelling is never shown
        row.append(CleanupRun(audio: d.timings?.audio, mode: mode == .strict ? "thorough" : "casual", seconds: seconds,
                              words: heard.split(separator: " ").count, wordsChanged: changed))
      }
      runs.append(row)
    }
  }
}
