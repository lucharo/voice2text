import Foundation
import V2TKeyboardCore

/// Where the keyboard debug log lives (#162), for the keyboard that writes it and the app that exports and
/// clears it. The writing itself is `KeyboardDebugLog` in V2TKeyboardCore.
enum KeyboardLogStore {
  /// The log switches itself off this long after it was turned on.
  static let lifetime: TimeInterval = 24 * 3600

  /// In the App Group, where the app can read it and `ios/tools/fetch_kb_log.sh` can copy it off the phone. The
  /// keyboard reaches it only with Full Access.
  static var groupDirectory: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Settings.group)?.appending(path: "KeyboardLog")
  }

  /// Where `copyForFetch` puts a copy of the log: the app's own Documents, which devicectl can read. It holds typed
  /// text, so it lasts only for the fetch: any launch without the fetch's token, and Clear log, delete it.
  static var fetchDirectory: URL { URL.documentsDirectory.appending(path: "KeyboardLog") }

  /// Replaces `fetchDirectory`'s copy with the log's files in `dir` as they are now, then writes `token` to its
  /// `copied` file last, so the fetch knows the copy is this launch's and complete.
  /// The copy is taken with the keyboard's writes held off (as Export reads it), and the token goes in only when
  /// every file copied, so a log moving to `keyboard.1.jsonl` mid-copy never passes for a whole one.
  static func copyForFetch(from dir: URL, token: String) {
    let fm = FileManager.default
    try? fm.removeItem(at: fetchDirectory)
    do {
      try fm.createDirectory(at: fetchDirectory, withIntermediateDirectories: true)
      try KeyboardDebugLog.copy(in: dir, to: fetchDirectory)
      try Data(token.utf8).write(to: fetchDirectory.appending(path: "copied"))
    } catch {
      try? fm.removeItem(at: fetchDirectory)
    }
  }

  /// Deletes the fetch's copy, if any.
  static func removeFetchCopy() { try? FileManager.default.removeItem(at: fetchDirectory) }

  /// The keyboard's own container: used when it cannot write to the App Group. The app cannot export from it.
  static var localDirectory: URL { URL.cachesDirectory.appending(path: "KeyboardLog") }
}
