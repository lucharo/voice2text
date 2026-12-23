import ArgumentParser
import Foundation
import Testing

@testable import V2TCommands
@testable import V2TStore

/// golden.json holds what Python's command prints and writes for the same made-up files (golden_commands.py). Its reasons for
/// refusing arguments are its own.
struct Golden: Decodable {
  struct Command: Decodable {
    let args: [String], `in`: String, out: JSONValue, err: String, status: Int32, files: [String: String]
  }
  struct Case: Decodable { let files: [String: String], commands: [Command] }
  let wispr: [[JSONValue]], cases: [Case]

  static let shared = try! JSONDecoder().decode(
    Golden.self, from: Data(contentsOf: Bundle.module.url(forResource: "golden", withExtension: "json")!))
}

private struct Root: ParsableCommand {
  static let configuration = CommandConfiguration(subcommands: Commands.all)
}

/// A user's folder of the test's own, and the command line in it.
private final class Desk: @unchecked Sendable {
  let home = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-\(UUID().uuidString.prefix(8))", isDirectory: true)
  private var out = "", err = ""
  var store: StoreFolder { StoreFolder(environment: ["HOME": home.path]) }

  init(_ files: [String: String] = [:]) throws {
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    for (name, text) in files {
      try FileManager.default.createDirectory(at: self[name].deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: self[name])
    }
  }
  deinit { try? FileManager.default.removeItem(at: home) }

  subscript(_ name: String) -> URL { home.appendingPathComponent(name) }
  func text(_ name: String) -> String? { (try? Data(contentsOf: self[name])).map { String(decoding: $0, as: UTF8.self) } }

  /// Runs one command. Text in both directions says `{home}` for this folder.
  func run(_ args: [String], given: String = "") throws -> (out: String, err: String, status: Int32) {
    var console = Console()
    console.folder = store
    console.skills = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../v2t/skills").standardizedFileURL
    console.timeZone = TimeZone(identifier: "Asia/Kolkata")!
    console.input = { Data(given.utf8) }
    console.output = { self.out += $0 }
    console.errors = { self.err += $0 }
    (out, err) = ("", "")
    var status: Int32 = 0
    try Console.$current.withValue(console) {
      var command = try Root.parseAsRoot(args.map { $0.replacingOccurrences(of: "{home}", with: home.path) })
      do { try command.run() } catch let end as ExitCode { status = end.rawValue }
    }
    let named = { (text: String) in text.replacingOccurrences(of: self.home.path, with: "{home}") }
    return (named(out), named(err), status)
  }
}

@Test(arguments: Golden.shared.cases.indices) func printsAndWritesWhatPythonDoes(number: Int) throws {
  let golden = Golden.shared.cases[number], desk = try Desk(golden.files)
  let wispr = try Database(desk["flow.sqlite"])
  try wispr.run("CREATE TABLE Dictionary (phrase TEXT, replacement TEXT, isDeleted INTEGER, frequencyUsed INTEGER)")
  for row in Golden.shared.wispr { try wispr.run("INSERT INTO Dictionary VALUES (?, ?, ?, ?)", row) }

  for command in golden.commands {
    let said = try desk.run(command.args, given: command.in), what = Comment(rawValue: command.args.joined(separator: " "))
    if case .list(let lines) = command.out {
      #expect(try said.out.split(separator: "\n").map { try #require(JSONValue(json: String($0))) } == lines, what)
    } else {
      #expect(.text(said.out) == command.out, what)
    }
    #expect(said.err == command.err, what)
    #expect(said.status == command.status, what)
    for name in [".v2t/dictionary.txt", ".v2t/config.toml", ".claude/CLAUDE.md", ".codex/AGENTS.md"] {
      #expect(desk.text(name) == command.files[name], what)
    }
  }
}

@Test func saysWhatAChangedSettingIsNow() throws {
  let desk = try Desk()
  let said = try desk.run(["config", "set", "cleanup.mode", "strict", "cleanup.apps.Slack", "none", "cleanup.apps.Mail", "default"])
  #expect(said.out == """
    cleanup.mode = "strict"  ({home}/.v2t/config.toml)
    cleanup.apps.Slack = "none"  ({home}/.v2t/config.toml)
    cleanup.apps.Mail = default  ({home}/.v2t/config.toml)

    """)
  let all = try desk.run(["config"]).out
  #expect(all.contains("\n[effective config]\n  transcription.backend = \"parakeet-coreml\"\n") && all.hasSuffix("\n  cleanup.apps = {\"Slack\":\"none\"}\n"))
}

@Test(arguments: [["cleanup.mode", "loose"], ["cleanup.mode"], ["cleanup.mode", "strict", "hotkey.key"]]) func changesNoSettingByAWrongCommand(change: [String]) throws {
  let desk = try Desk([".v2t/config.toml": "# mine\n"])
  #expect(throws: (any Error).self) { try desk.run(["config", "set"] + change) }
  #expect(desk.text(".v2t/config.toml") == "# mine\n")
}

@Test func tellsOfTheEngineThatRunsAndStopsIt() throws {
  for (arguments, signal, says) in [(["stop"], SIGTERM, "stopping"), (["stop", "--force"], SIGKILL, "force-stopped")] {
    let desk = try Desk([".v2t/run/v2t.lock": ""])
    let engine = Process()
    engine.executableURL = URL(fileURLWithPath: "/bin/sleep")
    engine.arguments = ["60"]
    // Swift's own threads block signals, and on Linux a child is born with what its thread blocks
    var term = sigset_t()
    sigemptyset(&term)
    sigaddset(&term, SIGTERM)
    pthread_sigmask(SIG_UNBLOCK, &term, nil)
    try engine.run()
    defer { engine.terminate() }
    let pid = engine.processIdentifier
    // the engine holds this lock; here the test does so for it
    let lock = try FileHandle(forUpdating: desk[".v2t/run/v2t.lock"])
    try lock.write(contentsOf: Data("\(pid)".utf8))
    #expect(RunLock.holder(in: desk.store) == nil, "one that has ended leaves its number")
    #expect(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
    try Data(#"{"pid": 4194304, "state": "idle"}"#.utf8).write(to: desk[".v2t/run/status.json"])
    #expect(try desk.run(["status"]).out.hasPrefix("off\t"))
    #expect(desk.text(".v2t/run/status.json") != nil, "the one that starts now may have written it since")
    try LiveStatus(in: desk.store).publish([
      "pid": .int(Int64(pid)), "state": "recording", "stt": "a|b", "cleanup": "off", "mode": "casual", "warning": "low\n input",
    ])

    #expect(try desk.run(["status"]).out == "recording\ta/b\toff\tcasual\t\tlow input\n")
    #expect(try desk.run(arguments).out == "\(says) v2t (pid \(pid))\n")
    engine.waitUntilExit()
    #expect(engine.terminationReason == .uncaughtSignal && engine.terminationStatus == signal)
  }
}

@Test func leavesInstructionsItCannotReadAlone() throws {
  let desk = try Desk([".claude/CLAUDE.md": "mine\n"]), files = FileManager.default, file = desk[".claude/CLAUDE.md"].path
  try files.setAttributes([.posixPermissions: 0], ofItemAtPath: file)
  #expect(throws: (any Error).self) { try desk.run(["agents", "install", "line", "claude"]) }
  try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
  #expect(desk.text(".claude/CLAUDE.md") == "mine\n")
}

/// Someone's dotfiles: the note goes into the file a symlink leads to, which keeps its permissions and odd bytes.
@Test func writesTheNoteThroughASymlink() throws {
  let desk = try Desk(["dotfiles/CLAUDE.md": "", ".claude/other": ""])
  let odd = Data([0x63, 0x61, 0x66, 0xE9, 0x0A])  // Latin-1
  try odd.write(to: desk["dotfiles/CLAUDE.md"])
  try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: desk["dotfiles/CLAUDE.md"].path)
  try FileManager.default.createSymbolicLink(at: desk[".claude/CLAUDE.md"], withDestinationURL: desk["dotfiles/CLAUDE.md"])
  _ = try desk.run(["agents", "install", "line", "claude"])
  #expect(try Data(contentsOf: desk["dotfiles/CLAUDE.md"]).starts(with: odd + Data("\nI dictate".utf8)))
  _ = try desk.run(["agents", "remove", "line", "claude"])
  let files = FileManager.default
  #expect(try Data(contentsOf: desk["dotfiles/CLAUDE.md"]) == odd)
  #expect(try files.attributesOfItem(atPath: desk["dotfiles/CLAUDE.md"].path)[.posixPermissions] as? Int == 0o640)
  #expect(try files.destinationOfSymbolicLink(atPath: desk[".claude/CLAUDE.md"].path) == desk["dotfiles/CLAUDE.md"].path)
}
