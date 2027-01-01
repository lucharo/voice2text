import Foundation
import Testing
import UIKit
@testable import V2T

@MainActor struct HistoryTests {
  let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-history-\(UUID().uuidString)")
  var file: URL { dir.appending(path: "history.json") }

  func dictation(_ text: String, _ seconds: TimeInterval) -> Dictation {
    Dictation(id: UUID(), text: text, date: Date(timeIntervalSince1970: seconds), language: "en")
  }

  @Test func startsEmptyWithoutAFile() {
    let history = History(file: file)

    #expect(history.items == [])
  }

  @Test func keepsNewestFirstAcrossARelaunch() throws {
    let first = dictation("first", 1_000), second = dictation("second", 2_000)
    let history = History(file: file)

    try history.add(first)
    try history.add(second)

    #expect(History(file: file).items == [second, first])
  }

  @Test func deleteRemovesOnlyThatDictationAndPersists() throws {
    let keep = dictation("keep", 1_000), drop = dictation("drop", 2_000)
    let history = History(file: file)
    try history.add(keep)
    try history.add(drop)

    try history.delete(drop.id)

    #expect(History(file: file).items == [keep])
  }

  @Test func failedDeleteKeepsTheListInOrderAndCanBeRetried() throws {
    let history = History(file: file)
    let first = dictation("first", 1000), second = dictation("second", 2000)
    try history.add(first)
    try history.add(second)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

    #expect(throws: (any Error).self) { try history.delete(second.id) }
    #expect(history.items == [second, first])
    #expect(History(file: file).items == [second, first])

    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    try history.delete(second.id)
    #expect(History(file: file).items == [first])
  }

  @Test func unreadableFileStartsEmptyAndIsKeptAside() throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data("not json".utf8).write(to: file)

    let history = History(file: file)

    #expect(history.items == [])
    #expect(!FileManager.default.fileExists(atPath: file.path()))
    #expect(try String(contentsOf: file.appendingPathExtension("unreadable"), encoding: .utf8) == "not json")
  }

  /// A history file iOS keeps locked (complete file protection, the device locked when a silent push launched the
  /// app) reads as no file at all; stood in for here by a file without read permission.
  func lock(_ f: URL) throws { try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: f.path) }
  func unlock(_ f: URL) throws { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path) }

  @Test func aLockedFileIsNotSavedOverAndIsReadOnUnlock() throws {
    let old = dictation("old", 1_000)
    try History(file: file).add(old)
    try lock(file)
    defer { try? unlock(file) }

    let history = History(file: file)
    let whileLocked = history.items
    #expect(throws: (any Error).self) { try history.add(dictation("new", 2_000)) }
    try unlock(file)
    NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

    #expect(whileLocked == [])
    #expect(history.items == [old])
    #expect(History(file: file).items == [old])
  }

  /// A dictation finished after unlocking, before the unlock notice was handled, still keeps the earlier ones.
  @Test func aSaveAfterUnlockReadsTheFileFirst() throws {
    let old = dictation("old", 1_000), new = dictation("new", 2_000)
    try History(file: file).add(old)
    try lock(file)
    defer { try? unlock(file) }
    let history = History(file: file)
    try unlock(file)

    try history.add(new)

    #expect(History(file: file).items == [new, old])
  }

  @Test func clearDeletesEveryDictationAndTheFile() throws {
    let history = History(file: file)
    try history.add(dictation("one", 1_000))
    try history.add(dictation("two", 2_000))

    try history.clear()

    #expect(history.items == [])
    #expect(FileManager.default.fileExists(atPath: file.path) == false)
    #expect(History(file: file).items == [])
  }

  /// A file that cannot be removed leaves the list as it is on disk, so Clear History can be tried again.
  @Test func aFailedClearKeepsEveryDictation() throws {
    let history = History(file: file)
    let one = dictation("one", 1_000)
    try history.add(one)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

    #expect(throws: (any Error).self) { try history.clear() }

    #expect(history.items == [one])
  }

  @Test func bytesIsZeroWithoutAFileAndGrowsWithDictations() throws {
    let history = History(file: file)
    #expect(history.bytes == 0)

    try history.add(dictation("a sentence someone said", 1_000))

    #expect(history.bytes > 0)
  }

  /// A history that once failed to decode is kept beside the file; it holds dictation text too, so Clear
  /// History removes it, and Storage counts it.
  @Test func clearAlsoRemovesAnUnreadableEarlierHistory() throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data("not json".utf8).write(to: file)
    let history = History(file: file)
    let unreadable = file.appendingPathExtension("unreadable")
    #expect(FileManager.default.fileExists(atPath: unreadable.path))
    #expect(history.items == [])
    #expect(history.hasFiles)
    #expect(history.bytes > 0)

    try history.clear()

    #expect(FileManager.default.fileExists(atPath: unreadable.path) == false)
    #expect(history.hasFiles == false)
    #expect(history.bytes == 0)
  }

  var inbox: URL { dir.appending(path: "inbox.jsonl") }

  func waiting(_ ds: Dictation...) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for d in ds { KeyboardDictationInbox.append(d, to: inbox) }
  }

  /// Dictations the keyboard finished by itself (#243) join History in date order, once: the inbox is emptied.
  @Test func takesTheKeyboardsDictationsInDateOrderOnce() throws {
    let older = dictation("older", 1_000), app = dictation("app", 2_000), newer = dictation("newer", 3_000)
    let history = History(file: file, inbox: inbox)
    try history.add(app)
    try waiting(older, newer)

    history.takeKeyboardDictations()
    history.takeKeyboardDictations()

    #expect(History(file: file).items == [newer, app, older])
    #expect(FileManager.default.fileExists(atPath: inbox.path) == false)
  }

  /// A save that fails keeps the keyboard's dictations waiting, for the next time the app comes forward.
  @Test func aFailedSaveKeepsTheKeyboardsDictationsWaiting() throws {
    let d = dictation("kept", 1_000)
    try waiting(d)
    let blocked = dir.appending(path: "blocked")
    try Data().write(to: blocked)  // a file where History's folder would go: the save cannot create it
    let history = History(file: blocked.appending(path: "history.json"), inbox: inbox)

    history.takeKeyboardDictations()

    #expect(history.items == [])
    #expect(KeyboardDictationInbox.read(from: inbox) == [d])
  }

  /// A quit after History was saved but before the inbox was emptied: the next take adds nothing twice.
  @Test func aDictationAlreadyInHistoryIsNotAddedTwice() throws {
    let d = dictation("once", 1_000)
    let history = History(file: file, inbox: inbox)
    try history.add(d)
    try waiting(d)

    history.takeKeyboardDictations()

    #expect(History(file: file).items == [d])
    #expect(FileManager.default.fileExists(atPath: inbox.path) == false)
  }

  /// A History of its own (the UI tests' seeded one) never takes the real keyboard's dictations.
  @Test func aHistoryWithoutAnInboxTakesNothing() throws {
    try waiting(dictation("not mine", 1_000))
    let history = History(file: file)

    history.takeKeyboardDictations()

    #expect(history.items == [])
    #expect(KeyboardDictationInbox.read(from: inbox).count == 1)
  }

  /// Dictations still waiting are History too: they count in its size and Clear History deletes them.
  @Test func clearAlsoDeletesTheKeyboardsWaitingDictations() throws {
    try waiting(dictation("waiting", 1_000))
    let history = History(file: file, inbox: inbox)
    #expect(history.hasFiles)
    #expect(history.bytes > 0)

    try history.clear()

    #expect(FileManager.default.fileExists(atPath: inbox.path) == false)
    #expect(history.hasFiles == false)
    history.takeKeyboardDictations()
    #expect(history.items == [])
  }
}
