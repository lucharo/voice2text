import ArgumentParser
import Foundation
import V2TDictation
import V2TStore

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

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
  /// Starts dictation. Without overrides the engine reads its settings when it starts listening for changes.
  public var start: (@Sendable (StoreFolder, Settings?) async -> Int32)?
  /// Ollama's own folder for models.
  public var ollama =
    ProcessInfo.processInfo.environment["OLLAMA_MODELS"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ollama/models")
  /// Where ffmpeg may be: an app's own PATH does not have Homebrew's.
  public var toolFolders =
    (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
  /// This program, and what `v2t update` needs: where the app may be, best first, where Homebrew notes that it installed it,
  /// macOS's own tools, and how a page or file is fetched.
  public var program = Bundle.main.executableURL ?? Bundle.main.bundleURL
  public var applications = [
    URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
  ]
  public var caskrooms = ["/opt/homebrew/Caskroom/voice2text", "/usr/local/Caskroom/voice2text"]
  public var macTools = URL(fileURLWithPath: "/usr/bin")
  public var download: @Sendable (_ from: URL, _ to: URL) async throws -> Void = Self.fetch
  /// Puts text on the clipboard. Nil where the output goes to a program, which has the text already.
  public var copy: (@Sendable (String) -> Bool)? = isatty(STDOUT_FILENO) == 1 ? Self.pbcopy : nil
  public var answer: @Sendable () -> String? = { readLine() }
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

  private static let fetch: @Sendable (URL, URL) async throws -> Void = { from, to in
    var request = URLRequest(url: from)
    request.setValue("voice2text", forHTTPHeaderField: "User-Agent")  // GitHub wants one
    let (file, answer) = try await URLSession.shared.download(for: request)
    let status = (answer as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else { throw Updates.Problem(description: "\(from.host ?? "the server") answered \(status)") }
    try FileManager.default.moveItem(at: file, to: to)
  }

  func say(_ line: String) { output(line + "\n") }
  func warn(_ line: String) { errors(line + "\n") }
  /// Says why a command found nothing to do, and ends it with status 1.
  func end(_ line: String) -> ExitCode {
    warn(line)
    return .failure
  }
}

/// `run` is also the default, so `v2t --strict` and `v2t run --strict` start the same engine.
public struct Commands: AsyncParsableCommand {
  public init() {}
  public static var configuration: CommandConfiguration {
    CommandConfiguration(
      commandName: "v2t", abstract: "Dictation on this Mac: hold the hotkey, speak, let go.",
      discussion: "Without a command it listens for the hotkey until it is stopped, as the Voice2Text app has it do.",
      version: "v2t \(Console.current.version)", subcommands: all, defaultSubcommand: RunCommand.self)
  }

  public static let all: [any ParsableCommand.Type] = [
    RunCommand.self, SetupCommand.self, MenubarCommand.self, ServiceCommand.self,
    HistoryCommand.self, DictionaryCommand.self, ConfigCommand.self, StatusCommand.self, StopCommand.self, AgentsCommand.self,
    TranscribeCommand.self, ServeCommand.self, BenchCommand.self, UpdateCommand.self,
  ]
}
