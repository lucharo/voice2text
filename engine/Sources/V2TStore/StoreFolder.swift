import Foundation

/// Where v2t keeps its files, as v2t/config.py finds them, so that Python and Swift use the same ones.
public struct StoreFolder: Sendable {
  /// $V2T_HOME, else v2t in $XDG_CONFIG_HOME, else ~/.v2t.
  public let home: URL
  /// $V2T_CONFIG, else config.toml in `home`.
  public let config: URL

  public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
    func named(_ name: String) -> URL? {
      guard let path = environment[name], !path.isEmpty else { return nil }
      guard path == "~" || path.hasPrefix("~/") else { return URL(fileURLWithPath: path) }
      return Self.user(environment).appendingPathComponent(String(path.dropFirst(2)))
    }
    home =
      named("V2T_HOME") ?? named("XDG_CONFIG_HOME")?.appendingPathComponent("v2t", isDirectory: true)
      ?? Self.user(environment).appendingPathComponent(".v2t", isDirectory: true)
    config = named("V2T_CONFIG") ?? home.appendingPathComponent("config.toml")
  }

  private static func user(_ environment: [String: String]) -> URL {
    if let home = environment["HOME"], !home.isEmpty { return URL(fileURLWithPath: home, isDirectory: true) }
    return FileManager.default.homeDirectoryForCurrentUser
  }

  public var dictionary: URL { home.appendingPathComponent("dictionary.txt") }
  /// Held around every read, change and write of the dictionary, by v2t's Python and the app's iCloud sync too.
  var dictionaryLock: URL { home.appendingPathComponent("dictionary.lock") }

  /// One row per dictation or transcribed file.
  public var history: URL { home.appendingPathComponent("history/history.sqlite") }
  /// The history written before the database, imported into it.
  var legacyHistory: URL { home.appendingPathComponent("history/transcriptions.jsonl") }

  /// What the running engine keeps: its state, its locks, recent recordings.
  var run: URL { home.appendingPathComponent("run", isDirectory: true) }
  /// Whether the Mac app is recording a new shortcut: it then leaves its process number here, and the hotkey starts nothing.
  public var hotkeyIsPaused: Bool {
    guard let text = try? String(contentsOf: run.appendingPathComponent("hotkey-paused"), encoding: .utf8),
      let app = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), app > 0
    else { return false }
    return kill(app, 0) == 0  // else an app that has quit since
  }
  /// Why v2t did not start or stopped, for the Mac app; empty where all is well.
  public func remember(problem: String) {
    let file = run.appendingPathComponent("last-error")
    guard !problem.isEmpty else { return _ = try? FileManager.default.removeItem(at: file) }
    try? makePrivate(run)
    try? write(Data(problem.split(whereSeparator: \.isWhitespace).joined(separator: " ").utf8), to: file)
  }

  /// Held around every read, change and write of the settings, by v2t's Python too.
  var configLock: URL { run.appendingPathComponent("config.lock") }

  /// Writes a file only this user can read, all of it or none: a write cut short leaves the old file. A symlink, as to
  /// someone's dotfiles, keeps pointing where it did.
  func write(_ data: Data, to file: URL) throws {
    let target = file.resolvingSymlinksInPath(), folder = target.deletingLastPathComponent()
    let new = folder.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: new.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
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
  func makePrivate(_ folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
  }
}
