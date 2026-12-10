import Foundation

/// The newest dictations, copied into the App Group for the keyboard's history (#278). History lives in the app's
/// own container, which the keyboard cannot read, so the app writes this copy each time History changes: text only,
/// no timings or audio. The keyboard adds its own dictations still waiting in its inbox, which History has not
/// taken yet.
enum RecentDictations {
  /// How many the keyboard can show.
  static let limit = 20

  static var file: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Settings.group)?.appending(path: "recent-dictations.json")
  }

  /// Writes the newest `limit` finished dictations of `items` (newest first), or removes the file when there are none.
  static func write(_ items: [Dictation], to url: URL? = file) {
    guard let url else { return }
    let recent = items.filter { !$0.isUnfinished && !$0.text.isEmpty }.sorted { $0.date > $1.date }.prefix(limit)
      .map { Dictation(id: $0.id, text: $0.text, heard: $0.heard, date: $0.date, language: $0.language) }
    if recent.isEmpty { try? FileManager.default.removeItem(at: url); return }
    guard let data = try? JSONEncoder.v2t.encode(Array(recent)) else { return }
    // readable after the first unlock: the keyboard only runs on an unlocked device, but the app may write while locked
    try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  /// The copy and the keyboard's own finished dictations not yet in it, newest first, at most `limit`.
  static func read(from url: URL? = file, inbox: URL? = KeyboardDictationInbox.file) -> [Dictation] {
    // the inbox first: the app writes its copy before it empties the inbox, so a dictation moving between the two
    // while the keyboard reads is in one of them
    let inboxed = KeyboardDictationInbox.read(from: inbox)
    let copied = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder.v2t.decode([Dictation].self, from: $0) } ?? []
    let known = Set(copied.map(\.id))
    let waiting = inboxed.filter { !$0.isUnfinished && !known.contains($0.id) }
    return Array((copied + waiting).sorted { $0.date > $1.date }.prefix(limit))
  }
}
