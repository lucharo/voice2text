import ArgumentParser
import Foundation
import V2TStore

struct AgentsCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "agents", abstract: "Give coding agents v2t's skills, and a note that you dictate.",
    usage: """
      v2t agents [--json]
      v2t agents install <skills|line> <claude|codex|pi>
      v2t agents remove <skills|line> <claude|codex|pi>
      """)

  enum Change: String, ExpressibleByArgument { case install, remove }
  enum Part: String, ExpressibleByArgument { case skills, line }

  @Argument var change: Change?
  @Argument var part: Part?
  @Argument var agent: CodingAgent?
  @Flag(help: "Print what each agent has as JSON, for the Mac app.") var json = false

  func validate() throws {
    if change != nil && agent == nil { throw ValidationError("say what, `skills` or `line`, and for which agent") }
  }

  func run() throws {
    let console = Console.current, skills = try Skill.all(in: console.skills), user = console.folder.user
    if let change, let part, let agent {
      switch (change, part) {
      case (.install, .skills): try skills.forEach { try $0.install(in: agent.skills(of: user)) }
      case (.remove, .skills): try skills.forEach { try $0.remove(from: agent.skills(of: user)) }
      case (.install, .line): try Note(agent.instructions(of: user)).add()
      case (.remove, .line): try Note(agent.instructions(of: user)).remove()
      }
      if !json {
        let place = part == .skills ? agent.skills(of: user) : agent.instructions(of: user)
        return console.say("\(change == .install ? "installed" : "removed") \(part.rawValue) for \(agent.name) at \(place.path)")
      }
    }

    let agents = try CodingAgent.allCases.map { agent in
      let folder = agent.skills(of: user), instructions = agent.instructions(of: user)
      return (agent: agent, folder: folder, instructions: instructions, isPresent: agent.root(of: user).isThere,
        states: skills.map { ($0.name, $0.state(in: folder)) }, hasLine: try Note(instructions).isThere())
    }
    if json {
      return console.say(try JSONValue.object([
        "line": .text(Note.line), "skills": .list(skills.map { .text($0.name) }),
        "harnesses": .list(agents.map {
          .object([
            "id": .text($0.agent.rawValue), "name": .text($0.agent.name), "present": .bool($0.isPresent),
            "skills_dir": .text($0.folder.path), "instructions": .text($0.instructions.path), "line_present": .bool($0.hasLine),
            "skills": .list($0.states.map { .object(["name": .text($0), "state": .text($1.rawValue)]) }),
          ])
        }),
      ]).json())
    }
    console.say("Shipped skills: \(skills.map(\.name).joined(separator: ", "))")
    console.say("Instruction line: \(Note.line)")
    for agent in agents {
      console.say("\(agent.agent.name) (\(agent.agent.rawValue)): \(agent.isPresent ? "present" : "not present")")
      console.say("  skills dir: \(agent.folder.path)")
      console.say("  instructions: \(agent.instructions.path)")
      console.say("  note line: \(agent.hasLine ? "present" : "missing")")
      for (name, state) in agent.states { console.say("  \(name): \(state.rawValue)") }
    }
  }
}

/// A coding agent v2t knows, and where it looks for skills and instructions.
enum CodingAgent: String, CaseIterable, ExpressibleByArgument {
  case claude, codex, pi

  var name: String {
    switch self {
    case .claude: "Claude Code"
    case .codex: "Codex"
    case .pi: "Pi"
    }
  }
  func root(of user: URL) -> URL {
    switch self {
    case .claude: user.appendingPathComponent(".claude")
    case .codex: user.appendingPathComponent(".codex")
    case .pi: user.appendingPathComponent(".pi/agent")
    }
  }
  func skills(of user: URL) -> URL {
    (self == .codex ? user.appendingPathComponent(".agents") : root(of: user)).appendingPathComponent("skills")
  }
  func instructions(of user: URL) -> URL {
    root(of: user).appendingPathComponent(self == .claude ? "CLAUDE.md" : "AGENTS.md")
  }
}

/// One of the skills that come with v2t: a folder.
struct Skill {
  enum State: String { case missing, outdated, installed }
  let folder: URL
  var name: String { folder.lastPathComponent }

  static func all(in folder: URL) throws -> [Skill] {
    guard let inside = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
      throw ValidationError("v2t's skills are not where they belong, in \(folder.path)")
    }
    return inside.filter { $0.files != nil }.sorted { $0.lastPathComponent < $1.lastPathComponent }.map(Skill.init)
  }

  /// Installed when every file is there and the same, and there is no other.
  func state(in skills: URL) -> State {
    let place = skills.appendingPathComponent(name)
    return !place.isThere ? .missing : place.files == folder.files ? .installed : .outdated
  }

  func install(in skills: URL) throws {
    try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
    try remove(from: skills)
    try FileManager.default.copyItem(at: folder, to: skills.appendingPathComponent(name))
  }

  func remove(from skills: URL) throws {
    let place = skills.appendingPathComponent(name)
    // of a symlink, only itself
    guard (try? FileManager.default.attributesOfItem(atPath: place.path)) != nil else { return }
    try FileManager.default.removeItem(at: place)
  }
}

/// The note in an agent's instructions that the user dictates. The rest of the file stays as it is, to the byte.
struct Note {
  private static let marker = "<!-- voice2text -->"
  /// The marker where a blank line went in before the note, to be taken out with it.
  private static let markerWithBlank = "<!-- voice2text +blank -->"
  static let line =
    "I dictate with voice2text (v2t), so my messages can contain misheard words. Whenever one looks wrong, find that message's "
    + "raw transcript with `v2t history \"<words near it>\" --raw` (it searches every dictation, not just the last) and offer to "
    + "add the fix to my v2t dictionary with the v2t-dictionary skill. \(marker)"

  let file: URL
  init(_ file: URL) { self.file = file }

  /// The file's lines, each with its end; none without a file. One that cannot be read is an error, never empty: `add`
  /// would write that over the user's words.
  private func lines() throws -> [Data] {
    var lines: [Data] = [], rest = file.isThere ? try Data(contentsOf: file) : Data()
    while !rest.isEmpty {
      let end = rest.firstIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? rest.endIndex
      lines.append(rest[..<end])
      rest = rest[end...]
    }
    return lines
  }

  private static func has(_ marker: String, _ line: Data) -> Bool { line.range(of: Data(marker.utf8)) != nil }
  private static func isOurs(_ line: Data) -> Bool { has(marker, line) || has(markerWithBlank, line) }
  private static func isBlank(_ line: Data) -> Bool { line.allSatisfy { [9, 10, 11, 12, 13, 32].contains($0) } }

  func isThere() throws -> Bool { try lines().contains(where: Self.isOurs) }

  func add() throws {
    let lines = try lines()
    guard !lines.contains(where: Self.isOurs) else { return }
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    var text = Data(lines.joined()), line = Self.line
    if !text.isEmpty {
      let end = Data("\n".utf8)
      if text.suffix(1) != end { text += end }
      if text.suffix(2) != end + end {
        text += end
        line = line.replacingOccurrences(of: Self.marker, with: Self.markerWithBlank)
      }
    }
    try write(text + Data("\(line)\n".utf8))
  }

  func remove() throws {
    let lines = try lines()
    guard lines.contains(where: Self.isOurs) else { return }
    var kept: [Data] = []
    for line in lines {
      guard Self.isOurs(line) else { kept.append(line); continue }
      if Self.has(Self.markerWithBlank, line), let last = kept.last, Self.isBlank(last) { kept.removeLast() }
    }
    try write(Data(kept.joined()))
  }

  private func write(_ text: Data) throws {
    let target = file.resolvingSymlinksInPath()
    let permissions = try? FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int
    try StoreFolder.replace(file, with: text, permissions: permissions ?? 0o644)
  }
}

extension URL {
  /// Whether there is something here, a symlink's target included.
  fileprivate var isThere: Bool { FileManager.default.fileExists(atPath: path) }

  /// What is in a folder, however deep: each file's content, and nil for a folder. Nil where this is no folder.
  fileprivate var files: [String: Data?]? {
    let folder = resolvingSymlinksInPath()
    var isFolder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue,
      let inside = try? FileManager.default.subpathsOfDirectory(atPath: folder.path)
    else { return nil }
    return Dictionary(uniqueKeysWithValues: inside.map { ($0, try? Data(contentsOf: folder.appendingPathComponent($0))) })
  }
}
