import Foundation
import Testing
@testable import V2T

/// The keyboard's copy of the newest dictations (#278): History writes it to the App Group on every change, and the
/// keyboard adds its own dictations still waiting in its inbox.
@MainActor struct RecentDictationsTests {
  let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-recent-\(UUID().uuidString)")
  var historyFile: URL { dir.appending(path: "history.json") }
  var recent: URL { dir.appending(path: "recent-dictations.json") }
  var inbox: URL { dir.appending(path: "keyboard-dictations.jsonl") }

  func dictation(_ text: String, _ seconds: TimeInterval, heard: String? = nil, audio: String? = nil) -> Dictation {
    Dictation(id: UUID(), text: text, heard: heard, date: Date(timeIntervalSince1970: seconds), language: "en",
              timings: DictationTimings(audio: 2, speech: 0.1, cleanup: nil, total: 0.2), audio: audio)
  }

  /// What the keyboard gets: text, heard, date and language; no timings.
  func copied(_ d: Dictation) -> Dictation {
    Dictation(id: d.id, text: d.text, heard: d.heard, date: d.date, language: d.language)
  }

  init() throws { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }

  @Test func historyChangesReachTheKeyboardsCopy() throws {
    let first = dictation("first", 1_000, heard: "first um"), second = dictation("second", 2_000)
    let history = History(file: historyFile, recent: recent)

    try history.add(first)
    try history.add(second)
    #expect(RecentDictations.read(from: recent, inbox: inbox) == [copied(second), copied(first)])

    try history.delete(second.id)
    #expect(RecentDictations.read(from: recent, inbox: inbox) == [copied(first)])

    try history.clear()
    #expect(!FileManager.default.fileExists(atPath: recent.path()))
  }

  /// A copy left by an earlier version, or one a failed write left stale, is rewritten from History at launch.
  @Test func loadingHistoryRewritesTheCopy() throws {
    let kept = dictation("kept", 1_000)
    try History(file: historyFile).add(kept)  // a History that writes no copy
    try Data("[]".utf8).write(to: recent)

    _ = History(file: historyFile, recent: recent)

    #expect(RecentDictations.read(from: recent, inbox: inbox) == [copied(kept)])
  }

  /// With no History at all, a copy left behind (a UI test's seeded dictations, say) is removed at launch.
  @Test func noHistoryRemovesTheCopy() throws {
    RecentDictations.write([dictation("left behind", 1_000)], to: recent)

    _ = History(file: historyFile, recent: recent)

    #expect(!FileManager.default.fileExists(atPath: recent.path()))
  }

  /// Unfinished dictations (a recording not transcribed yet) and empty ones have nothing to type; only the newest
  /// `limit` are kept.
  @Test func keepsOnlyTheNewestFinishedDictations() {
    let many = (0..<(RecentDictations.limit + 3)).map { dictation("d\($0)", TimeInterval($0)) }
    let unfinished = dictation("", 10_000, audio: "a.wav"), empty = dictation("", 9_000)

    RecentDictations.write(many + [unfinished, empty], to: recent)

    let expected = many.reversed().prefix(RecentDictations.limit).map(copied)
    #expect(RecentDictations.read(from: recent, inbox: inbox) == Array(expected))
  }

  /// The keyboard's own dictations waiting for the app to take them show too, in date order, once each; an unfinished
  /// one waiting in the inbox does not.
  @Test func addsTheKeyboardsWaitingDictations() {
    let old = dictation("old", 1_000), newer = dictation("newer", 3_000)
    RecentDictations.write([old], to: recent)
    let waiting = dictation("waiting", 2_000), unfinished = dictation("", 4_000, audio: "b.wav")
    KeyboardDictationInbox.append(waiting, to: inbox, announce: false)
    KeyboardDictationInbox.append(unfinished, to: inbox, announce: false)
    KeyboardDictationInbox.append(newer, to: inbox, announce: false)
    KeyboardDictationInbox.append(old, to: inbox, announce: false)  // History took it, its inbox line not yet removed

    // the inbox's own lines come as written; the copy's as History copied them
    #expect(RecentDictations.read(from: recent, inbox: inbox) == [newer, waiting, copied(old)])
  }

  @Test func readsNothingWithoutEitherFile() {
    #expect(RecentDictations.read(from: recent, inbox: inbox) == [])
  }
}
