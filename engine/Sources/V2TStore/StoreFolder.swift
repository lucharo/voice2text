import Foundation

/// Where v2t keeps its files, as v2t/config.py finds them, so that Python and Swift use the same ones.
public struct StoreFolder: Sendable {
  /// $V2T_HOME, else v2t in $XDG_CONFIG_HOME, else ~/.v2t.
  public let home: URL
  /// $V2T_CONFIG, else config.toml in `home`.
  public var config: URL
  /// The user's own folder.
  public let user: URL

  public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
    let home = environment["HOME"] ?? ""
    let user = home.isEmpty ? FileManager.default.homeDirectoryForCurrentUser : URL(fileURLWithPath: home, isDirectory: true)
    func named(_ name: String) -> URL? {
      guard let path = environment[name], !path.isEmpty else { return nil }
      guard path == "~" || path.hasPrefix("~/") else { return URL(fileURLWithPath: path) }
      return user.appendingPathComponent(String(path.dropFirst(2)))
    }
    self.user = user
    self.home =
      named("V2T_HOME") ?? named("XDG_CONFIG_HOME")?.appendingPathComponent("v2t", isDirectory: true)
      ?? user.appendingPathComponent(".v2t", isDirectory: true)
    config = named("V2T_CONFIG") ?? self.home.appendingPathComponent("config.toml")
  }

  public var dictionary: URL { home.appendingPathComponent("dictionary.txt") }
  /// Held around every read, change and write of the dictionary, by v2t's Python and the app's iCloud sync too.
  var dictionaryLock: URL { home.appendingPathComponent("dictionary.lock") }

  /// Markdown reports from `v2t bench`.
  package var benchmarks: URL { home.appendingPathComponent("benchmarks/results", isDirectory: true) }

  /// One row per dictation or transcribed file.
  public var history: URL { home.appendingPathComponent("history/history.sqlite") }
  /// The history written before the database, imported into it.
  var legacyHistory: URL { home.appendingPathComponent("history/transcriptions.jsonl") }

  /// What the running engine keeps: its state, its locks, recent recordings.
  package var run: URL { home.appendingPathComponent("run", isDirectory: true) }
  /// The audio of the dictation under way (`Unfinished`).
  package var unfinished: URL { run.appendingPathComponent("unfinished", isDirectory: true) }
  /// Whether the Mac app is recording a new shortcut: it then leaves its process number here, and the hotkey starts nothing.
  public var hotkeyIsPaused: Bool {
    guard let text = try? String(contentsOf: run.appendingPathComponent("hotkey-paused"), encoding: .utf8),
      let app = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), app > 0
    else { return false }
    return kill(app, 0) == 0  // else an app that has quit since
  }
  private var lastError: URL { run.appendingPathComponent("last-error") }
  /// Why v2t did not start or stopped, for the Mac app; empty where all is well.
  public var problem: String {
    ((try? String(contentsOf: lastError, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  }
  public func remember(problem: String) {
    guard !problem.isEmpty else { return _ = try? FileManager.default.removeItem(at: lastError) }
    try? makePrivate(run)
    try? write(Data(problem.split(whereSeparator: \.isWhitespace).joined(separator: " ").utf8), to: lastError)
  }

  /// Held around every read, change and write of the settings, by v2t's Python too.
  var configLock: URL { run.appendingPathComponent("config.lock") }

  /// Writes a file only this user can read.
  package func write(_ data: Data, to file: URL) throws { try Self.replace(file, with: data, permissions: 0o600) }

  /// Writes all of a file or none: a write cut short leaves the old one. A symlink, as to someone's dotfiles, keeps
  /// pointing where it did.
  public static func replace(_ file: URL, with data: Data, permissions: Int) throws {
    let target = file.resolvingSymlinksInPath(), folder = target.deletingLastPathComponent()
    let new = folder.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: new.path, contents: data, attributes: [.posixPermissions: permissions]) else {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: new.path])
    }
    guard rename(new.path, target.path) == 0 else {
      let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      try? FileManager.default.removeItem(at: new)
      throw error
    }
  }

  /// Makes the folder a file goes in, for this user only. One that is there already, outside v2t's, keeps its permissions.
  func makeParent(of file: URL) throws {
    let folder = file.resolvingSymlinksInPath().deletingLastPathComponent()
    if folder.path == home.resolvingSymlinksInPath().path || !FileManager.default.fileExists(atPath: folder.path) {
      try makePrivate(folder)
    }
  }

  /// Makes v2t's folder, or one in it, readable by this user only.
  package func makePrivate(_ folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
  }
}
