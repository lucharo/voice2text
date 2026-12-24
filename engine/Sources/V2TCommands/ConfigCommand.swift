import ArgumentParser
import Foundation
import V2TStore

struct ConfigCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "config", abstract: "Show or change the settings.",
    usage: """
      v2t config [--path] [--json]
      v2t config --init
      v2t config set <section.key> <value> ...
      """,
    discussion: "Several settings changed together are all written, or none is.")

  @Flag(name: .customLong("init"), help: "Write a config.toml that explains every setting, unless there is one.") var writesTemplate = false
  @Flag(help: "Print the paths only.") var path = false
  @Flag(help: "Print the paths and settings as JSON, for the Mac app.") var json = false
  @Argument(help: "'set', then settings and their values.") var change: [String] = []

  func validate() throws {
    guard change.isEmpty || (change[0] == "set" && change.count >= 3 && change.count % 2 == 1) else {
      throw ValidationError("say `v2t config set <section.key> <value>`, with a value for each setting")
    }
  }

  func run() throws {
    let console = Console.current, folder = console.folder
    if change.isEmpty, !json {  // these also help with a file that does not load
      if writesTemplate {
        try Settings.writeTemplate(in: folder)
        return console.say("wrote \(folder.config.path)")
      }
      let recordings = Recordings(in: folder)
      console.say("home:    \(folder.home.path)")
      console.say("config:  \(folder.config.path)" + (FileManager.default.fileExists(atPath: folder.config.path) ? "" : "  (using defaults; v2t config --init to create)"))
      console.say("history: \(folder.history.path)")
      console.say("audio:   \(recordings.kept.path)  (recent recordings + \(recordings.last.lastPathComponent), if keep_last_audio)")
      if path { return }
    }

    let changes = stride(from: 1, to: change.count, by: 2).map { (setting: change[$0], value: change[$0 + 1]) }
    let settings = try changes.isEmpty ? Settings.read(in: folder) : Settings.set(changes, in: folder), values = settings.values
    if !changes.isEmpty, settings.recordingsKept == 0 { Recordings(in: folder).deleteAll() }  // no engine need run for it
    if json { return console.say(try Self.json(settings, for: console)) }
    if changes.isEmpty {
      console.say("\n[effective config]")
      for name in Settings.names { console.say("  \(name) = \(try values[name]!.json())") }
    }
    for (setting, _) in changes {
      let value = values[setting] ?? settings.mode(ofApp: String(setting.dropFirst("cleanup.apps.".count))).map { .text($0) }
      console.say("\(setting) = \(try value?.json() ?? "default")  (\(folder.config.path))")
    }
  }

  private static func json(_ settings: Settings, for console: Console) throws -> String {
    let folder = console.folder
    func list(_ names: Set<String>) -> JSONValue { .list(names.sorted().map { .text($0) }) }
    func mode(_ id: String, _ label: String) -> JSONValue { .object(["id": .text(id), "label": .text(label)]) }
    var all: [String: JSONValue] = [
      "home": .text(folder.home.path), "config": .text(folder.config.path), "settings": .object(settings.values),
      "processing": .object([
        "modes": .list([mode("none", "Raw"), mode("cleanup", "Cleanup")]),
        "default_raw_apps": list(Settings.rawNames), "default_raw_bundles": list(Settings.rawBundles),
      ]),
    ]
    if let models = console.models { all["models"] = ModelRows(settings: settings, models: models(folder), ollama: console.ollama).json }
    return try JSONValue.object(all).json()
  }
}
