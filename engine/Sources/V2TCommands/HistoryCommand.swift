import ArgumentParser
import Foundation
import V2TStore

struct HistoryCommand: ParsableCommand {
  static let configuration = CommandConfiguration(commandName: "history", abstract: "Show or search past transcriptions.")

  @Argument(help: "Only entries whose raw or cleaned text has this in it.") var term: String?
  @Option(name: [.customShort("n"), .long], help: "How many recent entries to show; 0 for all.") var last = 10
  @Flag(help: "Show the raw transcription too.") var raw = false
  @Flag(help: "Print the entries as JSON, one a line.") var json = false

  func run() throws {
    let console = Console.current
    var records = try History(in: console.folder, version: "").records()
    if let term, !term.isEmpty {
      let wanted = term.lowercased()
      records = records.filter { "\($0.text("raw"))\n\($0.text("clean"))".lowercased().contains(wanted) }
    }
    if last > 0 { records = records.suffix(last) }
    guard !records.isEmpty else {
      let what = term.map { "no transcriptions match '\($0)'" } ?? "no transcriptions yet"
      throw console.end("\(what) (\(console.folder.history.path))")
    }
    if json { return try records.forEach { console.say(try JSONValue.object($0).json()) } }
    let entries = records.map { record in
      let texts = raw ? ["  raw:   \(record.text("raw"))", "  clean: \(record.text("clean"))"] : ["  \(record.text("clean"))"]
      return ([Self.heading(of: record, console)] + texts).joined(separator: "\n")
    }
    console.say(entries.joined(separator: "\n\n"))
  }

  /// When it was, how long it and each step took, the file it is from, and what the microphone did meanwhile.
  private static func heading(of record: History.Record, _ console: Console) -> String {
    let date = History.date(of: record)
    var parts = ["unknown time"]
    if let date {
      let format = DateFormatter()
      format.locale = Locale(identifier: "en_US_POSIX")
      format.timeZone = console.timeZone
      format.dateFormat = "yyyy-MM-dd HH:mm"
      parts = [format.string(from: date)]
    }
    if let seconds = record.number("audio_s") { parts.append(String(format: "%d:%02d audio", Int(seconds) / 60, Int(seconds) % 60)) }
    if let seconds = record.number("stt_s") { parts.append(String(format: "stt %.1fs", seconds)) }
    if let seconds = record.number("cleanup_s") { parts.append(String(format: "clean %.1fs", seconds)) }
    let source = record.text("source")
    if !source.isEmpty { parts.append(URL(fileURLWithPath: source).lastPathComponent) }
    if record["rate_mismatch"] == .bool(true), let rate = record.number("measured_rate") {
      parts.append(String(format: "mic sent %g kHz, resampled", rate / 1000))
    }
    let input = record.text("input_switched_to")
    if !input.isEmpty { parts.append("switched to \(input)") }
    if case .int(let row)? = record["id"], let date, let audio = Recordings(in: console.folder).file(of: row, from: date) {
      parts.append(audio.lastPathComponent)
    }
    return parts.joined(separator: " · ")
  }
}

extension [String: JSONValue] {
  /// Empty where there is none.
  func text(_ name: String) -> String {
    if case .text(let text)? = self[name] { text } else { "" }
  }
  /// Nil where there is none, or it is zero.
  func number(_ name: String) -> Double? {
    switch self[name] {
    case .int(let int)? where int != 0: Double(int)
    case .real(let real)? where real != 0: real
    default: nil
    }
  }
}
