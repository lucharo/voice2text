import ArgumentParser
import Foundation
import V2TStore

struct UpdateCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "update", abstract: "Whether a newer v2t is out, and how to get it.",
    discussion: "It asks GitHub, once a day at most.")

  @Flag(help: "Print it as JSON, for the Mac app.") var json = false
  @Option(help: ArgumentHelp("The app that asks.", visibility: .hidden)) var app: String?
  @Option(help: ArgumentHelp("Its version, where a newer one may have replaced it since.", visibility: .hidden)) var appVersion: String?
  @Option(help: ArgumentHelp("Download and check this version.", visibility: .hidden)) var stageApp: Updates.Version?
  @Option(help: ArgumentHelp("Put this version, downloaded before, in place of --bundle and open it.", visibility: .hidden))
  var swapApp: Updates.Version?
  @Option(help: .hidden) var bundle: String?

  func validate() throws {
    guard (swapApp == nil) == (bundle == nil) else { throw ValidationError("--swap-app and --bundle go together") }
  }

  func run() async throws {
    let console = Console.current, updates = Updates(console: console)
    do {
      if let stageApp { return console.say(try await updates.stage(stageApp).path) }
      if let swapApp, let bundle { return console.say(try updates.swap(swapApp, for: URL(fileURLWithPath: bundle)).path) }
    } catch { throw console.end("could not update v2t: \(error)") }

    let mine = appVersion ?? console.version
    let answer = try await updates.check(app.map { URL(fileURLWithPath: $0) } ?? updates.ownApp, version: mine)
    if json { return console.say(try JSONValue.object(answer).json()) }
    guard case .text(let newest)? = answer["latest"], let latest = Updates.Version(newest) else {
      throw console.end("v2t \(mine); GitHub could not be asked for the latest: \(answer.text("error"))")
    }
    guard let version = Updates.Version(mine) else {
      throw console.end("v2t \(mine) has no release number to compare with the latest, \(latest)")
    }
    guard version < latest else { return console.say("v2t is up to date (\(mine))") }
    let how = answer["update"] == true ? "update it from the menu of Voice2Text" : "get it the way you got this one"
    console.say("v2t \(latest) is out (you have \(mine)): \(how), or from https://github.com/lucharo/voice2text/releases")
  }
}

extension Updates.Version: ExpressibleByArgument {
  init?(argument: String) { self.init(argument) }
}
