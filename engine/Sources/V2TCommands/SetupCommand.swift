import ArgumentParser
import Foundation
import V2TStore

struct SetupCommand: ParsableCommand {
  static let configuration = CommandConfiguration(commandName: "setup", abstract: "Choose a speech model and cleanup for dictation.")

  func run() throws {
    let console = Console.current, folder = console.folder, files = FileManager.default
    func ask(_ prompt: String) throws -> String {
      console.output(prompt + ": ")
      guard let line = console.answer() else {
        throw console.end("v2t setup needs answers. Run it in a terminal, or use `v2t config --init` for the defaults.")
      }
      return line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    func pick(_ prompt: String, _ choices: [String]) throws -> Int {
      console.say(prompt)
      for (index, title) in choices.enumerated() { console.say("  \(index + 1)) \(title)") }
      guard let number = Int(try ask("  choice [1]")), (1...choices.count).contains(number) else { return 0 }
      return number - 1
    }

    if files.fileExists(atPath: folder.config.path), try !ask("\(folder.config.path) exists. Overwrite? [y/N]").hasPrefix("y") {
      return console.say("Keeping existing settings.")
    }
    let speech = OfferedSpeech.allCases
    let model = speech[try pick("Speech model:", speech.map(\.title))]
    let answer = try ask("Clean up punctuation and fillers? [Y/n]"), clean = answer.isEmpty || answer.hasPrefix("y")
    var engine = "mlx"
    if clean, console.toolFolders.contains(where: { files.isExecutableFile(atPath: $0 + "/ollama") }),
      try pick("Cleanup engine:", ["MLX (default)", "Ollama"]) == 1
    { engine = "ollama" }
    let settings = try Settings.set([
      ("transcription.backend", model.backend), ("transcription.model", model.model), ("cleanup.enabled", String(clean)),
      ("cleanup.engine", engine), ("cleanup.model", ""), ("cleanup.mode", "casual"),
    ], in: folder)
    console.say("wrote \(folder.config.path)")
    if engine == "ollama" { console.say("next: ollama pull \(settings.offeredCleanup.model.name)") }
  }
}
