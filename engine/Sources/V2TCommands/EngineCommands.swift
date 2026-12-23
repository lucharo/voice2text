import ArgumentParser
import Foundation
import V2TStore

struct StatusCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "status", abstract: "What the engine is doing.",
    discussion: "One line, with a tab between its state, speech model, cleanup model, mode, problem and last warning.")

  func run() throws {
    let console = Console.current
    var fields: [String]
    if let status = LiveStatus.read(in: console.folder) {
      fields = ["state", "stt", "cleanup", "mode", "error", "warning"].map(status.text)
    } else {
      let settings = try Settings.read(in: console.folder), problem = console.folder.problem
      fields = [
        problem.isEmpty ? "off" : "launch-error", settings.offeredSpeech.model.label,
        settings.cleanupEnabled ? settings.offeredCleanup.model.label : "off", settings.mode, problem, "",
      ]
    }
    fields = fields.map { $0.replacingOccurrences(of: "|", with: "/").split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    console.say(fields.joined(separator: "\t"))
  }
}

struct StopCommand: ParsableCommand {
  static let configuration = CommandConfiguration(commandName: "stop", abstract: "Stop the engine.")

  @Flag(help: "Stop it at once, whatever it is doing.") var force = false

  func run() throws {
    let console = Console.current
    guard let engine = RunLock.holder(in: console.folder) else {
      LiveStatus.clearOld(in: console.folder)
      console.say("not running")
      throw ExitCode.failure
    }
    guard kill(engine, force ? SIGKILL : SIGTERM) == 0 else {
      throw console.end("could not stop v2t (pid \(engine)): \(String(cString: strerror(errno)))")
    }
    console.say("\(force ? "force-stopped" : "stopping") v2t (pid \(engine))")
  }
}
