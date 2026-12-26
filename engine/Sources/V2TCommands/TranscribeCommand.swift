import ArgumentParser
import Foundation
import V2TDictation
import V2TStore

/// What the commands that need a model have in common.
struct ModelOptions: ParsableArguments {
  @Option(help: "Another config.toml.") var config: String?
  @Option(
    name: [.long, .customLong("backend")],
    help: "Another speech model: \(OfferedSpeech.allCases.map(\.label).joined(separator: ", ")).")
  var model: String?

  func folder(_ console: Console) throws -> StoreFolder {
    var folder = console.folder
    if let config {
      folder.config = URL(typed: config)
      guard FileManager.default.fileExists(atPath: folder.config.path) else { throw ValidationError("There is no \(config).") }
    }
    return folder
  }

  /// The settings with these over them, and the folder they are from.
  func settings(_ console: Console) throws -> (StoreFolder, Settings) {
    let folder = try folder(console)
    var settings = try Settings.read(in: folder)
    if let model {
      guard let offered = OfferedSpeech.allCases.first(where: { [$0.label, $0.name, $0.backend].contains(model) }) else {
        throw ValidationError("v2t has no speech model \(model). It has \(OfferedSpeech.allCases.map(\.label).joined(separator: ", ")).")
      }
      (settings.backend, settings.speechModel) = (offered.backend, offered.model)
    }
    return (folder, settings)
  }
}

struct TranscribeCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "transcribe", abstract: "Write audio and video files as text, on this Mac.",
    discussion: "The text goes to standard output, and to the clipboard in a terminal. Files other than 16 kHz WAV need ffmpeg.")

  enum Mode: String, EnumerableFlag {
    case casual, strict
    static func help(for mode: Mode) -> ArgumentHelp? {
      mode == .casual ? "Clean it: punctuation and fillers only." : "Clean it, and put it in better order."
    }
  }

  @Argument(help: "Audio or video files.") var files: [String]
  @Flag(help: "Clean the text with the cleanup model; without it the words stay as heard.") var clean = false
  @Flag(exclusivity: .exclusive) var mode: Mode?
  @OptionGroup var options: ModelOptions

  func run() async throws {
    let console = Console.current, models = try console.offeredModels(), cleans = clean || mode != nil
    var (folder, settings) = try options.settings(console)
    if let mode { settings.mode = mode.rawValue }
    let urls = files.map(URL.init(typed:))
    let missing = zip(files, urls).filter { (try? $1.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != false }.map(\.0)
    guard missing.isEmpty else { throw console.end("v2t transcribe: no such file: \(missing.joined(separator: ", "))") }

    let transcriber = Transcriber(settings, models, in: folder) { console.warn("  \($0)") }
    for notice in [transcriber.speech.notice, cleans ? transcriber.cleanup.notice : nil] { notice.map(console.warn) }
    let cleaning = cleans ? " + \(transcriber.cleanup.label) (\(settings.mode))" : ""
    console.warn("v2t transcribe · \(transcriber.speech.label)\(cleaning) · \(files.count) file\(files.count > 1 ? "s" : "")")
    console.warn("  loading \(transcriber.speech.label)…")
    do { try await transcriber.load() } catch {
      throw console.end("v2t transcribe: the model did not load: \(error)")
    }

    var texts: [String] = []
    for (number, file) in urls.enumerated() {
      let name = file.lastPathComponent
      do {
        let samples = try await AudioFile.samples(in: file, folders: console.toolFolders), seconds = Double(samples.count) / 16_000
        let count = files.count > 1 ? "[\(number + 1)/\(files.count)] " : ""
        console.warn("\(count)\(name)  (\(Int(seconds) / 60):\(String(format: "%02d", Int(seconds) % 60)))")
        let written = try await transcriber.write(samples, cleans: cleans)
        let took = written.speechSeconds + written.cleanupSeconds, speed = took > 0 ? String(format: " · %.0f× realtime", seconds / took) : ""
        console.warn("  ✓ \(written.text.words) words in \(String(format: "%.1f", took))s\(speed)")
        texts.append(files.count > 1 ? "# \(name)\n\(written.text)" : written.text)
        if settings.saveHistory { save(written, of: file, seconds, transcriber, cleans, in: folder, console) }
      } catch {  // the others are still worth having
        console.warn("  \(name): \(error)")
      }
    }
    let text = texts.joined(separator: "\n\n")
    console.say(text)
    if !text.isEmpty, let copy = console.copy, copy(text) { console.warn("✓ copied to clipboard (\(text.words) words)") }
    if texts.count < files.count { throw ExitCode.failure }
  }

  private func save(
    _ written: Transcriber.Written, of file: URL, _ seconds: Double, _ transcriber: Transcriber, _ cleans: Bool, in folder: StoreFolder,
    _ console: Console
  ) {
    let settings = transcriber.settings
    func rounded(_ value: Double, _ places: Double) -> JSONValue { .real((value * places).rounded() / places) }
    var row: History.Record = [
      "trigger": "file", "source": .text(file.path), "audio_s": rounded(seconds, 100),
      "backend": .text(settings.offeredSpeech.model.backend), "model": .text(transcriber.speech.name), "mode": .text(settings.mode),
      "stt_s": rounded(written.speechSeconds, 1000), "cleanup_s": rounded(written.cleanupSeconds, 1000),
      "replacements": .int(Int64(written.replaced)), "raw": .text(written.raw), "clean": .text(written.text), "outcome": "printed",
    ]
    if cleans { (row["cleanup_engine"], row["cleanup_model"]) = (.text(settings.cleanupEngine), .text(transcriber.cleanup.name)) }
    do { _ = try History(in: folder, version: console.version).append(row) } catch { console.warn("  could not save history: \(error)") }
  }
}

extension String {
  fileprivate var words: Int { split(whereSeparator: \.isWhitespace).count }
}
