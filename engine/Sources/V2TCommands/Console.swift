import ArgumentParser
import Foundation
import V2TStore

/// What the commands read and write besides their arguments. The tests put their own in its place.
public struct Console: Sendable {
  @TaskLocal public static var current = Console()

  public var folder = StoreFolder()
  /// The skills v2t gives to coding agents, a folder each. The program says where they are.
  public var skills = Bundle.main.bundleURL.appendingPathComponent("skills", isDirectory: true)
  public var timeZone = TimeZone.current
  public var input: @Sendable () -> Data = { FileHandle.standardInput.readDataToEndOfFile() }
  public var output: @Sendable (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) }
  public var errors: @Sendable (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) }

  public init() {}

  func say(_ line: String) { output(line + "\n") }
  func warn(_ line: String) { errors(line + "\n") }
  /// Says why a command found nothing to do, and ends it with status 1.
  func end(_ line: String) -> ExitCode {
    warn(line)
    return .failure
  }
}

/// The commands that need no model. The program adds those that do, and starts the engine when given none.
public enum Commands {
  public static let all: [any ParsableCommand.Type] = [
    HistoryCommand.self, DictionaryCommand.self, ConfigCommand.self, StatusCommand.self, StopCommand.self, AgentsCommand.self,
  ]
}
