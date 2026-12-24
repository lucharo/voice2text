import ArgumentParser
import Foundation
import V2TDictation
import V2TStore

/// What the commands read and write besides their arguments. The tests put their own in its place.
public struct Console: Sendable {
  @TaskLocal public static var current = Console()

  public var folder = StoreFolder()
  /// The skills v2t gives to coding agents, a folder each: the app's own, or beside a program that is in no app.
  public var skills = (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("skills", isDirectory: true)
  public var timeZone = TimeZone.current
  /// The models, for the commands that need one, and the version of v2t the history names. The program says both.
  public var models: (@Sendable (StoreFolder) -> any Models)?
  public var version = "dev"
  /// Where ffmpeg may be: an app's own PATH does not have Homebrew's.
  public var toolFolders =
    (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
  /// Puts text on the clipboard. Nil where the output goes to a program, which has the text already.
  public var copy: (@Sendable (String) -> Bool)? = isatty(STDOUT_FILENO) == 1 ? Self.pbcopy : nil
  public var input: @Sendable () -> Data = { FileHandle.standardInput.readDataToEndOfFile() }
  public var output: @Sendable (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) }
  public var errors: @Sendable (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) }

  public init() {}

  func offeredModels() throws -> any Models {
    guard let models else { throw end("this v2t has no models") }
    return models(folder)
  }

  private static let pbcopy: @Sendable (String) -> Bool = { text in
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
    process.standardInput = pipe
    guard (try? process.run()) != nil else { return false }
    pipe.fileHandleForWriting.write(Data(text.utf8))
    try? pipe.fileHandleForWriting.close()
    process.waitUntilExit()
    return process.terminationStatus == 0
  }

  func say(_ line: String) { output(line + "\n") }
  func warn(_ line: String) { errors(line + "\n") }
  /// Says why a command found nothing to do, and ends it with status 1.
  func end(_ line: String) -> ExitCode {
    warn(line)
    return .failure
  }
}

/// The commands. The program starts the engine when given none.
public enum Commands {
  public static let all: [any ParsableCommand.Type] = [
    HistoryCommand.self, DictionaryCommand.self, ConfigCommand.self, StatusCommand.self, StopCommand.self, AgentsCommand.self,
    TranscribeCommand.self, ServeCommand.self,
  ]
}
