import ArgumentParser
import V2TStore

struct RunCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "run", abstract: "Listen for the hotkey until stopped.",
    discussion: "These choices apply to this run only. They do not change config.toml.")

  @OptionGroup var options: ModelOptions
  @Option(help: "Which cleanup engine to use: mlx, ollama or apple.") var cleanupEngine: String?
  @Option(help: "Which cleanup model to use: \(OfferedCleanup.all.map(\.label).joined(separator: ", ")).") var cleanupModel: String?
  @Flag(help: "Paste the words as heard.") var noCleanup = false
  @Flag(exclusivity: .exclusive) var mode: TranscribeCommand.Mode?
  @Flag(help: "Pause music while recording.") var pauseMusic = false

  func run() async throws {
    let console = Console.current
    guard let start = console.start else { throw console.end("this v2t cannot start dictation") }
    if options.model == nil, cleanupEngine == nil, cleanupModel == nil, !noCleanup, mode == nil, !pauseMusic {
      throw ExitCode(await start(try options.folder(console), nil))
    }
    var (folder, settings) = try options.settings(console)
    if let cleanupEngine {
      guard OfferedCleanup.all.contains(where: { $0.engine == cleanupEngine }) else {
        throw ValidationError("Unknown cleanup engine \(cleanupEngine). Choose mlx, ollama or apple.")
      }
      if settings.cleanupEngine != cleanupEngine { settings.cleanupModel = "" }
      settings.cleanupEngine = cleanupEngine
    }
    if let cleanupModel {
      let offered = OfferedCleanup.all.filter { cleanupEngine == nil || $0.engine == cleanupEngine }
      guard let choice = offered.first(where: { [$0.label, $0.name].contains(cleanupModel) }) else {
        throw ValidationError("Unknown cleanup model \(cleanupModel). Choose: \(offered.map(\.label).joined(separator: ", ")).")
      }
      (settings.cleanupEngine, settings.cleanupModel) = (choice.engine, choice.model)
    }
    if noCleanup { settings.cleanupEnabled = false }
    if let mode { settings.mode = mode.rawValue }
    if pauseMusic { settings.pauseMusic = true }
    throw ExitCode(await start(folder, settings))
  }
}
