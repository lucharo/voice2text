import CloudKit
import Foundation
import Testing
import UIKit
@testable import V2T

/// The private iCloud database shared by every device in a test, counting the sync's calls to it. Saves are
/// conditional, as CloudKitDictionary's: a record changed on the server since the last fetch is merged (the later
/// entry, the union of learned words) instead of overwritten.
@MainActor final class FakeCloud: DictionaryCloud {
  var contents = CloudContents()
  var available = true
  var calls = 0
  /// Runs once, between a device's fetch and its save: another device saving meanwhile.
  var beforeNextSave: (() -> Void)?
  /// When set, each fetch, or each save, waits here before answering, as a slow network would.
  var hold: (() async -> Void)?
  var holdSave: (() async -> Void)?
  /// When set, fetches fail with it.
  var fetchError: Error?
  /// Subscriptions saved, by any device; the next `failingSubscriptions` fail.
  var subscriptions = 0
  var failingSubscriptions = 0
  private var fetched = CloudContents()

  func accountAvailable() async -> Bool { calls += 1; return available }
  func fetch() async throws -> CloudContents {
    calls += 1
    await hold?()
    if let fetchError { throw fetchError }
    fetched = contents
    return contents
  }
  func subscribe() async throws {
    if failingSubscriptions > 0 { failingSubscriptions -= 1; throw CKError(.networkUnavailable) }
    subscriptions += 1
  }
  func save(entries: DictionaryMerge.Records, learned: Set<String>?, while proceed: @escaping () -> Bool) async throws -> Bool {
    calls += 1
    await holdSave?()
    beforeNextSave?()
    beforeNextSave = nil
    guard proceed() else { throw CancellationError() }  // as CloudKitDictionary.upload, before each request
    var conflicted = false
    for (k, mine) in entries {
      let changed = contents.entries[k] != fetched.entries[k]
      conflicted = conflicted || changed
      contents.entries[k] = changed ? DictionaryMerge.merge([k: mine], contents.entries)[k]! : mine
    }
    if let learned {
      let changed = contents.learned != fetched.learned
      conflicted = conflicted || changed
      contents.learned = changed ? learned.union(contents.learned) : learned
    }
    return conflicted
  }

  var records: DictionaryMerge.Records { contents.entries }
  var learned: [String] { contents.learned.sorted() }
}

final class Clock {
  var now = Date(timeIntervalSince1970: 0)
  func at(_ seconds: TimeInterval) { now = Date(timeIntervalSince1970: seconds) }
}

/// One iPhone or iPad: its own App Group (dictionary file, sync state, settings), the shared cloud and clock.
@MainActor final class Device {
  let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-sync-\(UUID().uuidString)")
  let settings = Settings(defaults: UserDefaults(suiteName: "v2t-sync-\(UUID().uuidString)")!)
  let dictionary: PersonalDictionary
  let sync: ICloudSync
  /// How many times a sync told an open keyboard it wrote downloaded words.
  var keyboardTold = 0

  init(_ text: String, learned: [String] = [], model: String = "iPhone17,1", cloud: FakeCloud, clock: Clock) throws {
    self.clock = clock
    dictionary = PersonalDictionary(file: dir.appending(path: "dictionary.txt"), now: { clock.now })
    try dictionary.save(text)
    for w in learned { settings.learn(w) }
    var told: (() -> Void)?
    sync = ICloudSync(dictionary: dictionary, settings: settings, cloud: cloud, device: model, wrote: { told?() }, now: { clock.now })
    told = { [weak self] in self?.keyboardTold += 1 }
  }

  let clock: Clock
  /// A copy of this device's dictionary as the keyboard extension holds it.
  var keyboard: PersonalDictionary { PersonalDictionary(file: dictionary.file, writer: "keyboard", now: { [clock] in clock.now }) }
  var lines: [String] { dictionary.items.map(\.line) }
}

/// Serialized: a foreground notification reaches every started sync, so two tests must never overlap.
@MainActor @Suite(.serialized) struct ICloudSyncTests {
  let cloud = FakeCloud()
  let clock = Clock()

  func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }
  func by(_ device: String, _ app: String = "app") -> DictionaryMerge.Source { .init(device: device, app: app) }

  /// The Dictionary tab says when the last sync finished; a failed one keeps the earlier time, and a relaunch
  /// remembers it.
  @Test func theLastSyncTimeIsKeptAndAFailureLeavesIt() async throws {
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    #expect(phone.sync.lastSynced == nil)

    clock.at(10); await phone.sync.start().value
    #expect(phone.sync.lastSynced == at(10))
    #expect(!phone.sync.syncing)

    cloud.fetchError = CKError(.networkUnavailable)
    clock.at(20); await phone.sync.sync().value
    guard case .failed = phone.sync.status else { Issue.record("did not fail: \(phone.sync.status)"); return }
    #expect(phone.sync.lastSynced == at(10))
    #expect(ICloudSync(dictionary: phone.dictionary, settings: phone.settings, cloud: cloud).lastSynced == at(10))
  }

  /// A save that meets another device's newer record fetches once more; when that fetch fails, the sync failed, and
  /// the time shown stays the last whole sync's.
  @Test func aConflictWhoseFollowUpFetchFailsKeepsTheEarlierSyncTime() async throws {
    let phone = try Device("ai => AI\n", cloud: cloud, clock: clock)
    clock.at(10); await phone.sync.start().value
    #expect(phone.sync.lastSynced == at(10))

    clock.at(20); try phone.dictionary.save("ai => A.I.\n")
    cloud.beforeNextSave = { [cloud, at] in
      cloud.contents.entries["replace:ai"] = .init(line: "ai => Ai", time: at(30), source: .init(device: "iPad16,3", app: "app"))
      cloud.fetchError = CKError(.networkUnavailable)
    }
    await phone.sync.sync().value

    guard case .failed = phone.sync.status else { Issue.record("did not fail: \(phone.sync.status)"); return }
    #expect(phone.sync.lastSynced == at(10))
  }

  @Test(arguments: [
    (ICloudSync.Status.synced, false, 30.0, ICloudSummary(symbol: "checkmark.icloud", title: "Synced with iCloud", detail: "Mac, iPhone and iPad · just now", action: nil)),
    (.synced, false, 600, .init(symbol: "checkmark.icloud", title: "Synced with iCloud", detail: "Mac, iPhone and iPad · 10 min ago", action: nil)),
    (.synced, false, 7300, .init(symbol: "checkmark.icloud", title: "Synced with iCloud", detail: "Mac, iPhone and iPad · 2 h ago", action: nil)),
    (.synced, true, 30, .init(symbol: "arrow.triangle.2.circlepath.icloud", title: "Syncing…", detail: "With your Mac, iPhone and iPad", action: nil)),
    (.off, false, 30, .init(symbol: "icloud.slash", title: "iCloud sync off", detail: "Only on this iPhone", action: .turnOn)),
    (.failed("Offline"), false, 30, .init(symbol: "exclamationmark.icloud", title: "Not synced", detail: "Offline", action: .retry)),
    // Try again: the retry shows as running, without a second Try again
    (.failed("Offline"), true, 30, .init(symbol: "arrow.triangle.2.circlepath.icloud", title: "Syncing…", detail: "With your Mac, iPhone and iPad", action: nil)),
    (.off, true, 30, .init(symbol: "icloud.slash", title: "iCloud sync off", detail: "Only on this iPhone", action: .turnOn)),
  ])
  func theICloudLineSaysWhereTheDictionaryIs(status: ICloudSync.Status, syncing: Bool, ago: TimeInterval, expected: ICloudSummary) {
    let now = at(100_000)
    #expect(ICloudSummary.of(status, syncing: syncing, lastSynced: now.addingTimeInterval(-ago), device: "iPhone", now: now) == expected)
  }

  @Test func twoDevicesWithDifferentEntriesConvergeToTheUnion() async throws {
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    let pad = try Device("Fluide\nai => AI\n", cloud: cloud, clock: clock)

    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value
    clock.at(3); await phone.sync.sync().value

    #expect(phone.lines == ["Claude", "ai => AI", "Fluide"])
    #expect(pad.lines == ["Fluide", "ai => AI", "Claude"])
  }

  @Test func aDeletionReachesOtherDevicesAndAnOlderSnapshotCannotBringItBack() async throws {
    let phone = try Device("Claude\nFluide\n", cloud: cloud, clock: clock)
    let pad = try Device("", cloud: cloud, clock: clock)
    let oldPad = try Device("", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value
    clock.at(3); await oldPad.sync.start().value  // has Fluide, and then stays away while it is deleted

    clock.at(4); try phone.dictionary.remove("Fluide")
    await phone.sync.sync().value
    clock.at(5); await pad.sync.sync().value
    clock.at(6); await oldPad.sync.sync().value
    clock.at(7); await phone.sync.sync().value

    #expect(phone.lines == ["Claude"])
    #expect(pad.lines == ["Claude"])
    #expect(oldPad.lines == ["Claude"])
    #expect(cloud.records == ["term:claude": .init(line: "Claude", time: .distantPast),
                              "term:fluide": .init(line: nil, time: at(4), source: by("iPhone17,1"))])
  }

  @Test func theSameEntryEditedOnTwoDevicesKeepsTheLaterEdit() async throws {
    let phone = try Device("ai => AI\n", cloud: cloud, clock: clock)
    let pad = try Device("", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value

    clock.at(10); try phone.dictionary.save("ai => A.I.\n")
    clock.at(11); try pad.dictionary.save("AI => Ai\n")
    await phone.sync.sync().value
    await pad.sync.sync().value
    await phone.sync.sync().value

    #expect(phone.dictionary.text == "AI => Ai\n")
    #expect(pad.dictionary.text == "AI => Ai\n")
  }

  /// The keyboard writes the App Group while the app is closed; the app's next sync finds the word and sends it,
  /// saying the keyboard on this device added it.
  @Test func aWordTheKeyboardAddedWhileTheAppWasClosedIsUploaded() async throws {
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value

    clock.at(2); try phone.keyboard.addTerm("marimo")
    await phone.sync.sync().value

    #expect(cloud.records == ["term:claude": .init(line: "Claude", time: .distantPast),
                              "term:marimo": .init(line: "marimo", time: at(2), source: by("iPhone17,1", "keyboard"))])
  }

  /// Each change records the device and whether the keyboard or the app made it; once synced, the keyboard's
  /// mark is spent, so a later edit in the app is the app's.
  @Test func eachChangeSaysWhichDeviceAndWhetherTheKeyboardOrTheAppMadeIt() async throws {
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    clock.at(1); await pad.sync.start().value
    clock.at(2); try pad.keyboard.addTerm("marimo")
    try pad.dictionary.addReplacement(heard: "ai", written: "AI")
    await pad.sync.sync().value

    clock.at(3); try pad.dictionary.save("Marimo\nai => AI\n")
    await pad.sync.sync().value

    #expect(cloud.records == ["term:marimo": .init(line: "Marimo", time: at(3), source: by("iPad16,3")),
                              "replace:ai": .init(line: "ai => AI", time: at(2), source: by("iPad16,3"))])
  }

  @Test func aFirstSyncOnAnEmptyDeviceDownloadsEverything() async throws {
    let phone = try Device("Claude\nai => AI\n", learned: ["marimo"], cloud: cloud, clock: clock)
    let pad = try Device(PersonalDictionary.header, cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value

    clock.at(2); await pad.sync.start().value

    #expect(pad.dictionary.text == PersonalDictionary.header + "ai => AI\nClaude\n")
    #expect(pad.settings.learnedWords == ["marimo"])
  }

  @Test func aFirstSyncWithAnEmptyCloudUploadsEverything() async throws {
    let phone = try Device("Claude\nai => AI\n", learned: ["kian", "marimo"], cloud: cloud, clock: clock)

    clock.at(1); await phone.sync.start().value

    #expect(cloud.records == ["term:claude": .init(line: "Claude", time: .distantPast), "replace:ai": .init(line: "ai => AI", time: .distantPast)])
    #expect(cloud.learned == ["kian", "marimo"])
    #expect(phone.sync.status == .synced)
  }

  @Test func learnedWordsFromTwoDevicesBecomeTheirUnion() async throws {
    let phone = try Device("", learned: ["marimo"], cloud: cloud, clock: clock)
    let pad = try Device("", learned: ["kian"], cloud: cloud, clock: clock)

    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value
    clock.at(3); await phone.sync.sync().value

    #expect(phone.settings.learnedWords == ["kian", "marimo"])
    #expect(pad.settings.learnedWords == ["kian", "marimo"])
    #expect(cloud.learned == ["kian", "marimo"])
  }

  /// Only entries sync: comments, blank lines and a replacement missing a side stay where they are, while an
  /// entry from iCloud is added and one deleted there goes.
  @Test func commentsAndHeaderLinesSurviveAMergeUntouched() async throws {
    let pad = try Device("Fluide\nKian\n", cloud: cloud, clock: clock)
    clock.at(1); await pad.sync.start().value
    clock.at(5); try pad.dictionary.save("Fluide\n")  // Kian deleted at 5
    await pad.sync.sync().value
    let phone = try Device("# mine\nClaude\n\n# names\nKian\nbad =>\n", cloud: cloud, clock: clock)

    clock.at(6); await phone.sync.start().value  // a first sync: this device's Kian is older than the deletion

    #expect(phone.dictionary.text == "# mine\nClaude\n\n# names\nbad =>\nFluide\n")
  }

  /// A device's first sync, also one that had sync off until now, cannot tell its old entries from new ones: an
  /// entry deleted elsewhere goes, and one iCloud has never seen goes up.
  @Test func aFirstSyncHonoursADeletionMadeElsewhere() async throws {
    let phone = try Device("Claude\nFluide\n", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); try phone.dictionary.remove("Fluide")
    await phone.sync.sync().value
    let pad = try Device("Fluide\nKian\n", cloud: cloud, clock: clock)

    clock.at(10); await pad.sync.start().value

    #expect(pad.lines == ["Kian", "Claude"])
    #expect(cloud.records == ["term:claude": .init(line: "Claude", time: .distantPast),
                              "term:fluide": .init(line: nil, time: at(2), source: by("iPhone17,1")),
                              "term:kian": .init(line: "Kian", time: .distantPast)])
  }

  /// After its first sync, even an empty one, a device's new entry is a deliberate change and beats an older deletion.
  @Test func aWordAddedAfterTheFirstSyncBeatsAnEarlierDeletion() async throws {
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    clock.at(1); await pad.sync.start().value
    let phone = try Device("marimo\n", cloud: cloud, clock: clock)
    clock.at(2); await phone.sync.start().value
    clock.at(3); try phone.dictionary.remove("marimo")
    await phone.sync.sync().value

    clock.at(4); try pad.keyboard.addTerm("marimo")
    await pad.sync.sync().value

    #expect(pad.lines == ["marimo"])
    #expect(cloud.records == ["term:marimo": .init(line: "marimo", time: at(4), source: by("iPad16,3", "keyboard"))])
  }

  /// Last writer wins by when an entry was changed, not when its device synced: an edit made offline at 10 loses
  /// to one made at 20 elsewhere, though it reaches iCloud later.
  @Test func anOfflineEditLosesToALaterEditSyncedFirst() async throws {
    let phone = try Device("ai => AI\n", cloud: cloud, clock: clock)
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value

    clock.at(10); try phone.dictionary.save("ai => A.I.\n")
    clock.at(20); try pad.dictionary.save("ai => Ai\n")
    await pad.sync.sync().value
    clock.at(30); await phone.sync.sync().value

    #expect(phone.dictionary.text == "ai => Ai\n")
    #expect(cloud.records == ["replace:ai": .init(line: "ai => Ai", time: at(20), source: by("iPad16,3"))])
  }

  /// The same for a deletion: one made offline at 10 loses to an edit made at 20 elsewhere.
  @Test func anOfflineDeletionLosesToALaterEditSyncedFirst() async throws {
    let phone = try Device("ai => AI\n", cloud: cloud, clock: clock)
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value

    clock.at(10); try phone.dictionary.remove("ai => AI")
    clock.at(20); try pad.dictionary.save("ai => Ai\n")
    await pad.sync.sync().value
    clock.at(30); await phone.sync.sync().value

    #expect(phone.dictionary.text == "ai => Ai\n")
    #expect(cloud.records == ["replace:ai": .init(line: "ai => Ai", time: at(20), source: by("iPad16,3"))])
  }

  /// A download whose sync state could not be written is still not a change made here: when the entry it
  /// deleted is added again elsewhere (by a device whose clock reads earlier), the re-addition wins.
  @Test func aDownloadWhoseSyncStateWasNotWrittenIsNotALocalChange() async throws {
    let phone = try Device("Fluide\n", cloud: cloud, clock: clock)
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value
    clock.at(10); try pad.dictionary.remove("Fluide")
    await pad.sync.sync().value
    let state = phone.sync.stateFile.path()
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: state)
    clock.at(20); await phone.sync.sync().value  // writes the deletion, then fails to write its sync state
    try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: state)
    guard case .failed = phone.sync.status else { Issue.record("the state write did not fail: \(phone.sync.status)"); return }

    clock.at(15); try pad.dictionary.addTerm("Fluide")
    await pad.sync.sync().value
    clock.at(30); await phone.sync.sync().value

    #expect(phone.lines == ["Fluide"])
    #expect(cloud.records == ["term:fluide": .init(line: "Fluide", time: at(15), source: by("iPad16,3"))])
  }

  /// An entry deleted at 10 and added again at 30 on one device, with no sync between, beats a deletion made at 20
  /// elsewhere, though the file ends as it was at the last sync.
  @Test func aReAdditionBeatsAnEarlierDeletionElsewhereThoughTheFileLooksUnchanged() async throws {
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value

    clock.at(10); try phone.dictionary.remove("Claude")
    clock.at(30); try phone.dictionary.addTerm("Claude")
    clock.at(20); try pad.dictionary.remove("Claude")
    await pad.sync.sync().value
    clock.at(40); await phone.sync.sync().value

    #expect(phone.lines == ["Claude"])
    #expect(cloud.records == ["term:claude": .init(line: "Claude", time: at(30), source: by("iPhone17,1"))])
  }

  /// An entry added and deleted again between two syncs still deletes the copy another device made earlier.
  @Test func anEntryAddedAndDeletedBetweenSyncsDeletesItElsewhere() async throws {
    let phone = try Device("", cloud: cloud, clock: clock)
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value
    clock.at(5); try pad.dictionary.addTerm("Claude")
    await pad.sync.sync().value

    clock.at(10); try phone.dictionary.addTerm("Claude")
    clock.at(12); try phone.dictionary.remove("Claude")
    await phone.sync.sync().value
    clock.at(20); await pad.sync.sync().value

    #expect(pad.lines == [])
    #expect(cloud.records == ["term:claude": .init(line: nil, time: at(12), source: by("iPhone17,1"))])
  }

  /// A write that failed (a full disk) leaves the entry as it was, with its earlier change time: the edit it failed
  /// to make is not dated onto the old line, so the old line still loses to a later edit elsewhere.
  @Test func aFailedWriteKeepsTheTimeOfTheChangeStillOnDisk() async throws {
    let phone = try Device("ai => AI\n", cloud: cloud, clock: clock)
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value
    clock.at(10); try phone.dictionary.save("ai => A.I.\n")
    let file = phone.dictionary.file.path()
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file)
    clock.at(30); let failed = (try? phone.dictionary.save("ai => A.I.!\n")) == nil
    try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file)
    guard failed else { Issue.record("the dictionary write did not fail"); return }

    clock.at(20); try pad.dictionary.save("ai => Ai\n")
    await pad.sync.sync().value
    clock.at(40); await phone.sync.sync().value

    #expect(phone.dictionary.text == "ai => Ai\n")
    #expect(cloud.records == ["replace:ai": .init(line: "ai => Ai", time: at(20), source: by("iPad16,3"))])
  }

  /// A failed write's note names a line that never reached the disk. If iCloud then brings that same line, and
  /// the sync state fails to save, the note must not date the download: a later edit elsewhere still wins.
  @Test func aFailedWritesNoteNeverDatesTheSameLineDownloadedLater() async throws {
    let phone = try Device("ai => AI\n", cloud: cloud, clock: clock)
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value
    let file = phone.dictionary.file.path(), state = phone.sync.stateFile.path()
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file)
    clock.at(30); let writeFailed = (try? phone.dictionary.save("ai => A.I.\n")) == nil
    try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file)
    clock.at(20); try pad.dictionary.save("ai => A.I.\n")
    await pad.sync.sync().value
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: state)
    clock.at(22); await phone.sync.sync().value  // downloads the pad's line, then fails to save its sync state
    try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: state)
    guard writeFailed, case .failed = phone.sync.status else { Issue.record("a write did not fail: \(phone.sync.status)"); return }

    clock.at(25); try pad.dictionary.save("ai => Ai\n")
    await pad.sync.sync().value
    clock.at(40); await phone.sync.sync().value

    #expect(phone.dictionary.text == "ai => Ai\n")
    #expect(cloud.records == ["replace:ai": .init(line: "ai => Ai", time: at(25), source: by("iPad16,3"))])
  }

  /// Sync turned off while an upload is on its way: nothing more goes up, and the switch's line stays Off.
  @Test func turningSyncOffDuringAnUploadSendsNothingMore() async throws {
    let phone = try Device("Claude\n", learned: ["marimo"], cloud: cloud, clock: clock)
    cloud.beforeNextSave = { phone.settings.iCloudSyncEnabled = false }  // the switch, between fetch and save

    clock.at(1); await phone.sync.start().value

    #expect(cloud.contents == CloudContents())
    #expect(phone.sync.status == .off)
  }

  /// A save that meets a newer server record leaves the server's winner there; the sync then fetches again, so
  /// this device uses the winning rule (and the learned words the server merged) straight away.
  @Test func aSaveThatMeetsANewerServerRecordBringsTheWinnerHere() async throws {
    let phone = try Device("ai => AI\n", cloud: cloud, clock: clock)
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value

    clock.at(10); try phone.dictionary.save("ai => A.I.\n")
    cloud.beforeNextSave = { [cloud, at] in  // the pad saves its later edit between the phone's fetch and save
      cloud.contents.entries["replace:ai"] = .init(line: "ai => Ai", time: at(20), source: .init(device: "iPad16,3", app: "app"))
      cloud.contents.learned = ["kian"]
    }
    await phone.sync.sync().value

    #expect(phone.dictionary.text == "ai => Ai\n")
    #expect(phone.settings.learnedWords == ["kian"])
    #expect(phone.sync.status == .synced)
  }

  /// The keyboard keeps words while the app applies a download, each reading and writing back the one array: no
  /// word from either side is lost.
  @Test func wordsTheKeyboardKeepsDuringADownloadAllStay() async {
    let suite = "v2t-learn-\(UUID().uuidString)"
    let kept = (0..<100).map { "kept\($0)" }, downloaded = Set((0..<100).map { "cloud\($0)" })

    await withTaskGroup(of: Void.self) { group in
      for w in kept { group.addTask { Settings(defaults: UserDefaults(suiteName: suite)!).learn(w) } }
      group.addTask { _ = try? Settings(defaults: UserDefaults(suiteName: suite)!).learn(downloaded) }
    }

    #expect(Settings(defaults: UserDefaults(suiteName: suite)!).learnedWords == Set(kept).union(downloaded))
  }

  @Test func switchedOffItReadsAndWritesNothing() async throws {
    let pad = try Device("Fluide\n", learned: ["kian"], cloud: cloud, clock: clock)
    clock.at(1); await pad.sync.start().value
    let before = cloud.contents, calls = cloud.calls
    let phone = try Device("Claude\n", learned: ["marimo"], cloud: cloud, clock: clock)
    phone.settings.iCloudSyncEnabled = false

    clock.at(2); await phone.sync.start().value
    await phone.sync.sync().value

    #expect(phone.dictionary.text == "Claude\n")
    #expect(phone.settings.learnedWords == ["marimo"])
    #expect(cloud.contents == before)
    #expect(cloud.calls == calls)
    #expect(cloud.subscriptions == 1)  // the pad's
    #expect(!FileManager.default.fileExists(atPath: phone.sync.stateFile.path()))
    #expect(phone.sync.status == .off)
  }

  @Test func overTheSizeLimitItWritesNothingAndSaysWhy() async throws {
    let huge = String(repeating: "a", count: CloudKitDictionary.recordLimit / 2)
    let phone = try Device("Claude\n\(huge)\n", learned: ["marimo"], cloud: cloud, clock: clock)
    cloud.contents.learned = ["kian"]
    let before = cloud.contents

    clock.at(1); await phone.sync.start().value

    #expect(cloud.contents == before)
    #expect(phone.dictionary.text == "Claude\n\(huge)\n")
    #expect(phone.settings.learnedWords == ["marimo"])
    #expect(!FileManager.default.fileExists(atPath: phone.sync.stateFile.path()))
    #expect(phone.sync.status == .tooLarge(bytes: CloudKitDictionary.recordLimit + "term:".count + 8))
    let line = ICloudSummary.of(phone.sync.status, syncing: false, lastSynced: nil, device: "iPhone")
    #expect(line.title == "Not synced")
    #expect(line.detail.hasPrefix("An entry or your kept words take ") && line.detail.hasSuffix(", over iCloud's 1 MB"))
  }

  @Test func withNoICloudAccountItSaysItIsWaitingAndTouchesNothing() async throws {
    cloud.available = false
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)

    clock.at(1); await phone.sync.start().value

    #expect(phone.sync.status == .waitingForICloud)
    #expect(cloud.contents == CloudContents())
    #expect(cloud.subscriptions == 0)
    #expect(!FileManager.default.fileExists(atPath: phone.sync.stateFile.path()))
    #expect(ICloudSummary.of(phone.sync.status, syncing: false, lastSynced: nil, device: "iPhone")
      == .init(symbol: "icloud", title: "Waiting for iCloud", detail: "Sign in to iCloud in Settings", action: nil))
  }

  /// No push arrived from iCloud (the app was force-quit, or iOS held it back): a change made on another device is
  /// fetched when the app comes back to the foreground.
  @Test func returningToTheForegroundFetchesChangesMadeElsewhere() async throws {
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    let pad = try Device("", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value
    try pad.dictionary.addTerm("Fluide")
    clock.at(3); await pad.sync.sync().value

    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    for _ in 0..<200 where phone.lines.count < 2 { try await Task.sleep(for: .milliseconds(10)) }

    #expect(phone.lines == ["Claude", "Fluide"])
  }

  // MARK: Pushes from iCloud

  /// A word added on the iPad wakes the iPhone app, launched in the background: no window opened, so nothing had
  /// started the sync. The push syncs, and tells iOS it brought new data.
  @Test func aPushSyncsAChangeMadeElsewhereAndSaysItBroughtNewData() async throws {
    let pad = try Device("", model: "iPad16,3", cloud: cloud, clock: clock)
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    clock.at(1); await pad.sync.start().value
    try pad.dictionary.addTerm("Fluide")
    clock.at(2); await pad.sync.sync().value

    let result = await phone.sync.handlePush(subscriptionID: CloudKitDictionary.subscriptionID)

    #expect(result == .newData)
    #expect(phone.lines == ["Claude", "Fluide"])
  }

  @Test func aPushThatBringsOnlyKeptWordsSaysItBroughtNewData() async throws {
    let pad = try Device("", learned: ["marimo"], cloud: cloud, clock: clock)
    let phone = try Device("", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value

    let result = await phone.sync.handlePush(subscriptionID: CloudKitDictionary.subscriptionID)

    #expect(result == .newData)
    #expect(phone.settings.learnedWords == ["marimo"])
  }

  /// The push for this device's own upload, or one iOS delivered late: the sync finds nothing new.
  @Test func aPushWithNothingNewSaysNoData() async throws {
    let phone = try Device("Claude\n", learned: ["marimo"], cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value

    let result = await phone.sync.handlePush(subscriptionID: CloudKitDictionary.subscriptionID)

    #expect(result == .noData)
    #expect(phone.lines == ["Claude"])
  }

  @Test func aPushThatIsNotTheDictionarysTouchesNothing() async throws {
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)

    let result = await phone.sync.handlePush(subscriptionID: nil)

    #expect(result == .noData)
    #expect(cloud.calls == 0)
  }

  @Test func aPushWhoseSyncFailsSaysFailed() async throws {
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    cloud.fetchError = CKError(.networkUnavailable)

    let result = await phone.sync.handlePush(subscriptionID: CloudKitDictionary.subscriptionID)

    #expect(result == .failed)
  }

  /// iOS gives a push 30 seconds: a sync still fetching at the deadline answers failed then, and finishes later.
  @Test func aPushStillSyncingAtTheDeadlineSaysFailedAndTheSyncFinishesLater() async throws {
    let pad = try Device("Fluide\n", cloud: cloud, clock: clock)
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    clock.at(1); await pad.sync.start().value
    let (released, release) = AsyncStream<Void>.makeStream()
    cloud.hold = { for await _ in released { return } }

    let result = await phone.sync.handlePush(subscriptionID: CloudKitDictionary.subscriptionID, deadline: .milliseconds(50))
    cloud.hold = nil
    release.yield()
    await phone.sync.sync().value  // waits for the held sync, then runs once more

    #expect(result == .failed)
    #expect(phone.lines == ["Claude", "Fluide"])
  }

  /// Saved once per launch, not at every sync, and again when the iCloud account changes: the new account has none.
  @Test func theSubscriptionIsSavedOnceAndAgainAfterAnAccountChange() async throws {
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    await phone.sync.sync().value
    let first = cloud.subscriptions

    NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
    for _ in 0..<200 where cloud.subscriptions < 2 { try await Task.sleep(for: .milliseconds(10)) }

    #expect(first == 1)
    #expect(cloud.subscriptions == 2)
  }

  @Test func aSubscriptionThatFailsLetsTheSyncGoOnAndIsTriedAgainAtTheNextSync() async throws {
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    cloud.failingSubscriptions = 1

    clock.at(1); await phone.sync.start().value
    let afterFirst = (cloud.subscriptions, phone.sync.status, cloud.records.keys.sorted())
    await phone.sync.sync().value

    #expect(afterFirst.0 == 0)
    #expect(afterFirst.1 == .synced)
    #expect(afterFirst.2 == ["term:claude"])
    #expect(cloud.subscriptions == 1)
  }

  /// A background push can sync while the keyboard is open in another app: a sync that writes downloaded words
  /// tells it to reload them, and one that writes nothing does not.
  @Test func aSyncThatWritesDownloadedWordsTellsAnOpenKeyboard() async throws {
    let pad = try Device("", learned: ["marimo"], cloud: cloud, clock: clock)
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    clock.at(1); await phone.sync.start().value
    clock.at(2); await pad.sync.start().value
    let before = phone.keyboardTold

    _ = await phone.sync.handlePush(subscriptionID: CloudKitDictionary.subscriptionID)
    let afterDownload = phone.keyboardTold
    _ = await phone.sync.handlePush(subscriptionID: CloudKitDictionary.subscriptionID)

    #expect(before == 0)
    #expect(afterDownload == 1)
    #expect(phone.keyboardTold == 1)
  }

  /// The words are written before the upload, which can outlast the time iOS gives a push: the keyboard is told
  /// then, not once the upload ends.
  @Test func anOpenKeyboardIsToldBeforeAStalledUpload() async throws {
    let pad = try Device("", learned: ["marimo"], cloud: cloud, clock: clock)
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    clock.at(1); await pad.sync.start().value
    let (released, release) = AsyncStream<Void>.makeStream()
    cloud.holdSave = { for await _ in released { return } }

    let result = await phone.sync.handlePush(subscriptionID: CloudKitDictionary.subscriptionID, deadline: .milliseconds(100))
    let told = phone.keyboardTold
    cloud.holdSave = nil
    release.yield()
    await phone.sync.sync().value

    #expect(result == .failed)
    #expect(told == 1)
    #expect(cloud.records.keys.sorted() == ["term:claude"])
  }

  /// Before the first unlock after a restart the App Group's files cannot be read (stood in for by a file without
  /// read permission): a push then syncs nothing, rather than taking the dictionary for empty.
  @Test func aPushWhileTheDictionaryCannotBeReadSyncsNothing() async throws {
    let pad = try Device("Fluide\n", cloud: cloud, clock: clock)
    let phone = try Device("Claude\n", cloud: cloud, clock: clock)
    clock.at(1); await pad.sync.start().value
    let file = phone.dictionary.file.path()
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file) }
    let calls = cloud.calls

    let result = await phone.sync.handlePush(subscriptionID: CloudKitDictionary.subscriptionID)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)

    #expect(result == .noData)
    #expect(cloud.calls == calls)
    #expect(try String(contentsOf: phone.dictionary.file, encoding: .utf8) == "Claude\n")
  }
}
