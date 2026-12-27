import ArgumentParser
import Foundation

struct MenubarCommand: ParsableCommand {
  static let configuration = CommandConfiguration(commandName: "menubar", abstract: "Open the installed Voice2Text app.")
  enum Action: String, ExpressibleByArgument { case install, open, build }
  @Argument(help: "install or open; build gives the build command.") var action: Action = .install

  func run() throws {
    let console = Console.current
    if action == .build {
      throw console.end("In the voice2text repository, run: python3 scripts/build_app.py app build/Voice2Text.app")
    }
    let app = try console.installedApp()
    try console.call(console.macTools.appendingPathComponent("open"), [app.path])
  }
}

struct ServiceCommand: ParsableCommand {
  static let configuration = CommandConfiguration(commandName: "service", abstract: "Control Voice2Text and Start at Login.")
  enum Action: String, ExpressibleByArgument { case install, start, stop, status, uninstall }
  @Argument(help: "install or uninstall Start at Login; start, stop or status for the app.") var action: Action

  func run() throws {
    let console = Console.current, app = try console.installedApp()
    // An older app would ignore --service, open the menu and never return.
    let plist = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
    let info = plist.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
    if let mine = Updates.Version(console.version) {
      guard let its = Updates.Version(info?["CFBundleShortVersionString"] as? String ?? ""), its >= mine else {
        throw console.end("Update Voice2Text first: \(Console.install)")
      }
    }
    try console.call(app.appendingPathComponent("Contents/MacOS/Voice2Text"), ["--service", action.rawValue])
  }
}

private extension Console {
  static let install = "curl -fsSL https://v2t.luischav.es/install.sh | sh"

  func installedApp() throws -> URL {
    for folder in applications {
      let app = folder.appendingPathComponent("Voice2Text.app", isDirectory: true)
      if FileManager.default.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/Voice2Text").path) { return app }
    }
    throw end("Install Voice2Text first: \(Self.install)")
  }

  func call(_ program: URL, _ arguments: [String]) throws {
    let task = Process(), pipe = Pipe()
    task.executableURL = program
    task.arguments = arguments
    task.standardOutput = pipe
    task.standardError = pipe
    do { try task.run() } catch { throw end("Could not start \(program.lastPathComponent): \(error.localizedDescription)") }
    let reply = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    task.waitUntilExit()
    guard task.terminationStatus == 0 else {
      throw end(reply.isEmpty ? "\(program.lastPathComponent) failed." : reply.trimmingCharacters(in: .newlines))
    }
    output(reply)
  }
}
