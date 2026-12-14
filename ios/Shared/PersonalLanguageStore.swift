import Foundation
import V2TKeyboardCore

/// Where the on-device personal word and word-pair counts live (#191), shared by the keyboard (which reads and
/// updates them) and the app (which shows the count summary and resets them).
///
/// Counts are persisted exclusively inside the App Group container so tapping Reset in the app always deletes
/// everything the keyboard wrote. Without Full Access the App Group is unavailable to the keyboard, so nothing
/// is written to a separate container the app cannot clear.
enum PersonalLanguageStore {
  /// Darwin notification posted when the app resets learned suggestions or flips the switch.
  static let changedNotification = "es.luischav.v2t.personal.changed"

  /// Flush pending in-memory counts after this many newly kept words (plus on disappear/background).
  static let flushEveryWords = 25

  static var groupDirectory: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Settings.group)?.appending(path: "PersonalModel")
  }

  @discardableResult
  static func clear(in directory: URL? = groupDirectory, now: Date = Date()) -> Bool {
    guard let dir = directory else { return false }
    let ok = PersonalLanguageModel.clear(in: dir, now: now)
    if ok { DictationChannel.post(changedNotification) }
    return ok
  }

  static func notifyChanged() {
    DictationChannel.post(changedNotification)
  }

  static func stats(in directory: URL? = groupDirectory) -> PersonalLanguageModel.Stats {
    guard let dir = directory else {
      return PersonalLanguageModel.Stats(uniqueWords: 0, uniquePairs: 0, totalWords: 0, knownWords: 0)
    }
    return PersonalLanguageModel.stats(in: dir)
  }

  static func bytes(in directory: URL? = groupDirectory) -> Int {
    guard let dir = directory else { return 0 }
    return PersonalLanguageModel.bytes(in: dir)
  }
}
