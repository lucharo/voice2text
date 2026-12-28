import Foundation
import V2TCore
import V2TStore

/// Newer releases of v2t: whether there is one, and how the app on this Mac becomes it (v2t/update.py). The app holds the
/// engine, so they are one version.
struct Updates {
  struct Problem: Error, CustomStringConvertible { let description: String }

  /// `0.5.16`, and nothing but numbers: no pre-release counts.
  struct Version: Comparable, CustomStringConvertible {
    let description: String
    private let numbers: [Int]

    init?(_ text: String) {
      let parts = text.split(separator: ".", omittingEmptySubsequences: false)
      numbers = parts.compactMap { $0.allSatisfy { ("0"..."9").contains($0) } ? Int($0) : nil }
      guard numbers.count == parts.count else { return nil }
      description = text
    }
    static func < (a: Self, b: Self) -> Bool { a.numbers.lexicographicallyPrecedes(b.numbers) }
    static func == (a: Self, b: Self) -> Bool { a.numbers == b.numbers }
  }

  /// How the app was installed: by Homebrew, as a download of ours, or some other way that is not for us to update.
  enum Route: String { case cask, direct, other }

  private static let page = "https://github.com/lucharo/voice2text/releases/download"
  static let latest = URL(string: "https://api.github.com/repos/lucharo/voice2text/releases/latest")!
  static func zip(_ version: Version) -> URL { URL(string: "\(page)/v\(version)/Voice2Text-\(version).zip")! }

  let console: Console
  private var files: FileManager { .default }
  private var staged: URL { console.folder.run.appendingPathComponent("staged-app", isDirectory: true) }

  // MARK: is there one

  /// `latest` and `checked_at` of the last good answer, and `error` after a failed read. GitHub is asked only where the
  /// answer is a day old and none has failed within the hour.
  func release(at now: Double = Date().timeIntervalSince1970) async throws -> [String: JSONValue] {
    try console.folder.makePrivate(console.folder.run)
    // the menu and a terminal may ask at once: one asks GitHub, the other reads its answer
    let lock = try await FileLock(console.folder.run.appendingPathComponent("update-check.lock"))
    defer { lock.release() }

    let cache = console.folder.run.appendingPathComponent("update-check.json")
    var known: [String: JSONValue] = [:]
    if let text = try? String(contentsOf: cache, encoding: .utf8), case .object(let old)? = JSONValue(json: text) { known = old }
    func isWithin(_ seconds: Double, _ name: String) -> Bool { known[name]?.number.map { now - $0 < seconds } == true }
    if isWithin(24 * 3600, "checked_at") || isWithin(3600, "failed_at") { return known }

    do {
      known = ["latest": .text(try await newest().description), "checked_at": .real(now)]
    } catch {  // offline, say: the last good answer still holds
      (known["failed_at"], known["error"]) = (.real(now), .text((error as? Problem)?.description ?? error.localizedDescription))
    }
    try console.folder.write(Data(JSONValue.object(known).json().utf8), to: cache)
    return known
  }

  private func newest() async throws -> Version {
    let answer = try scratch()
    defer { try? files.removeItem(at: answer) }
    let file = answer.appendingPathComponent("latest.json")
    try await console.download(Self.latest, file)
    guard case .object(let release)? = JSONValue(json: try String(contentsOf: file, encoding: .utf8)), case .text(let tag)? = release["tag_name"],
      tag.hasPrefix("v"), let version = Version(String(tag.dropFirst()))
    else { throw Problem(description: "GitHub's answer names no release") }
    return version
  }

  /// What `v2t update --json` prints. The commands of `commands` run in order while `app` goes on; it then quits, and once it
  /// has gone `relaunch` runs, which opens the new one.
  func check(_ app: URL?, version: String, at now: Double = Date().timeIntervalSince1970) async throws -> [String: JSONValue] {
    var answer = try await release(at: now), commands: [[String]] = [], relaunch: [String] = [], route: Route?
    answer["failed_at"] = nil
    if let app {
      let its = self.route(of: app)
      route = its
      if case .text(let text)? = answer["latest"], let latest = Version(text), let mine = Version(version), mine < latest {
        let v2t = console.program.path
        switch its {
        case .cask:
          guard let brew = tool("brew") else { break }
          (commands, relaunch) = ([[brew, "upgrade", "--cask", "voice2text"]], ["/usr/bin/open", app.path])
        case .direct:
          commands = [[v2t, "update", "--stage-app", text]]
          // a failed swap leaves the old app, which opens again
          let script = #""$1" update --swap-app "$2" --bundle "$3" || /usr/bin/open "$3""#
          relaunch = ["/bin/sh", "-c", script, "sh", v2t, text, app.path]
        case .other: break
        }
      }
    }
    func words(_ all: [String]) -> JSONValue { .list(all.map { .text($0) }) }
    return [
      "engine_version": .text(console.version), "app_version": app == nil ? .null : .text(version), "latest": .null, "checked_at": .null,
      "error": .null, "app_route": route.map { .text($0.rawValue) } ?? .null, "update": .bool(!commands.isEmpty),
      "commands": .list(commands.map(words)), "restart": "app", "relaunch": words(relaunch),
    ].merging(answer) { _, known in known }
  }

  /// The app this command is part of, however it was called.
  var ownApp: URL? {
    var folder = console.program.resolvingSymlinksInPath()
    while folder.path != "/" {
      if folder.pathExtension == "app" { return folder }
      folder.deleteLastPathComponent()
    }
    return nil
  }

  private func route(of app: URL) -> Route {
    let copies = console.applications.map { $0.appendingPathComponent(Self.app).resolvingSymlinksInPath().path }
    let its = app.resolvingSymlinksInPath().path
    // not a build folder's, nor a second one in the user's own folder: which of the two would open then?
    guard copies.first(where: files.fileExists) == its else { return .other }
    // Homebrew's copy is the one in /Applications, and its record of it can outlast it
    if its == copies.first, console.caskrooms.contains(where: files.fileExists) { return .cask }
    return (try? verify(app)) == nil ? .other : .direct
  }

  private func tool(_ name: String) -> String? { console.toolFolders.map { $0 + "/" + name }.first(where: files.isExecutableFile) }

  // MARK: from here to there

  private static let app = "Voice2Text.app"
  private static let requirement =
    #"=anchor apple generic and certificate leaf[subject.OU] = "7V3HZUL435" and identifier "com.lucharo.voice2text""#

  /// Whether `app` is one we signed, and whole.
  private func verify(_ app: URL) throws {
    guard files.fileExists(atPath: app.path) else { throw Problem(description: "there is no \(app.path)") }
    try run("codesign", "--verify", "--deep", "--strict", "-R", Self.requirement, app.path)
  }

  private func run(_ tool: String, _ arguments: String...) throws {
    let process = Process(), said = Pipe()
    process.executableURL = console.macTools.appendingPathComponent(tool)
    process.arguments = arguments
    (process.standardOutput, process.standardError) = (FileHandle.nullDevice, said)
    try process.run()
    let words = String(decoding: said.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw Problem(description: "\(tool) failed: \(words.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
  }

  private func scratch() throws -> URL {
    let folder = staged.appendingPathComponent("tmp-\(UUID().uuidString)", isDirectory: true)
    try console.folder.makePrivate(staged)
    try console.folder.makePrivate(folder)
    return folder
  }
  private func staged(_ version: Version) -> URL { staged.appendingPathComponent("Voice2Text-\(version).app", isDirectory: true) }

  /// Downloads and checks a release, while the app goes on.
  func stage(_ version: Version) async throws -> URL {
    let work = try scratch(), target = staged(version)
    defer { try? files.removeItem(at: work) }
    let zip = work.appendingPathComponent("app.zip"), unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
    try await console.download(Self.zip(version), zip)
    try run("ditto", "-x", "-k", zip.path, unpacked.path)
    let app = unpacked.appendingPathComponent(Self.app)
    try verify(app)
    guard EngineProbe.answers(in: app, version: version.description) else { throw Problem(description: EngineProbe.advice) }
    try? files.removeItem(at: target)
    try files.moveItem(at: app, to: target)
    return target
  }

  /// Puts the staged release in place of `app`, which has quit, and opens it. Where that fails the old one is there still.
  func swap(_ version: Version, for app: URL) throws -> URL {
    let target = app.resolvingSymlinksInPath(), staged = staged(version)
    guard target.lastPathComponent == Self.app else { throw Problem(description: "\(target.path) is not \(Self.app)") }
    try verify(staged)
    let folder = target.deletingLastPathComponent(), mark = UUID().uuidString
    let new = folder.appendingPathComponent(".\(Self.app).new.\(mark)"), old = folder.appendingPathComponent(".\(Self.app).old.\(mark)")
    defer { try? files.removeItem(at: new) }
    try run("ditto", staged.path, new.path)
    // The staged app may have changed since download, and policy may differ in the destination folder.
    try verify(new)
    guard EngineProbe.answers(in: new, version: version.description) else { throw Problem(description: EngineProbe.advice) }
    let isThere = files.fileExists(atPath: target.path)
    if isThere { try files.moveItem(at: target, to: old) }
    do { try files.moveItem(at: new, to: target) } catch {
      if isThere { try files.moveItem(at: old, to: target) }
      throw error
    }
    for done in [old, staged] { try? files.removeItem(at: done) }
    try run("open", target.path)
    return target
  }
}

extension JSONValue {
  fileprivate var number: Double? {
    switch self {
    case .int(let int): Double(int)
    case .real(let real): real
    default: nil
    }
  }
}
