import Foundation

/// Where v2t keeps its files, as v2t/config.py finds them, so that Python and Swift use the same ones.
public struct StoreFolder: Sendable {
  /// $V2T_HOME, else v2t in $XDG_CONFIG_HOME, else ~/.v2t.
  public let home: URL

  public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
    func folder(_ name: String) -> URL? {
      guard let path = environment[name], !path.isEmpty else { return nil }
      guard path == "~" || path.hasPrefix("~/") else { return URL(fileURLWithPath: path, isDirectory: true) }
      return Self.user(environment).appendingPathComponent(String(path.dropFirst(2)), isDirectory: true)
    }
    home =
      folder("V2T_HOME") ?? folder("XDG_CONFIG_HOME")?.appendingPathComponent("v2t", isDirectory: true)
      ?? Self.user(environment).appendingPathComponent(".v2t", isDirectory: true)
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

  /// Writes a file only this user can read, all of it or none: a write cut short leaves the old file. A symlink, as to
  /// someone's dotfiles, keeps pointing where it did.
  func write(_ text: String, to file: URL) throws {
    let target = file.resolvingSymlinksInPath(), folder = target.deletingLastPathComponent()
    let new = folder.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: new.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: new.path])
    }
    guard rename(new.path, target.path) == 0 else {
      let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      try? FileManager.default.removeItem(at: new)
      throw error
    }
  }

  /// Makes v2t's folder, or one in it, readable by this user only.
  func makePrivate(_ folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
  }
}
