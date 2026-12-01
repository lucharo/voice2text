import Foundation

// Tests for the Mac's iCloud dictionary sync (v2t/native/DictionarySync.swift) against an in-memory iCloud.
// Built and run by tests/native/run.zsh as a plain executable, with the sync's sources and the dictionary code
// the iPhone app shares; the merge rules themselves are tested by the iPhone app (ios/Tests/CloudKitDictionaryTests.swift).

/// The user's private database, in memory: entry records by key, and every save made.
@MainActor final class MemoryCloud: DictionaryCloud {
  var entries: DictionaryMerge.Records = [:]
  var learned: Set<String> = ["kept"]
  var account = true
  /// Runs while the account is checked, before it answers.
  var onAccount: (() -> Void)?
  var saves: [DictionaryMerge.Records] = []
  var learnedSaves = 0
  /// Runs at each fetch, before it answers: another device's change, or an edit to the file mid-sync.
  var onFetch: (() -> Void)?
  /// When set, each fetch waits here before answering, as a slow network would.
  var hold: (() async -> Void)?
  var fetches = 0

  func accountAvailable() async -> Bool { onAccount?(); return account }
  func fetch() async throws -> CloudContents {
    fetches += 1
    await hold?()
    onFetch?()
    return CloudContents(entries: entries, learned: learned)
  }
  func save(entries new: DictionaryMerge.Records, learned: Set<String>?, while proceed: @escaping () -> Bool) async throws -> Bool {
    saves.append(new)
    if learned != nil { learnedSaves += 1 }
    entries.merge(new) { $1 }
    return false
  }
  func subscribe() async throws {}  // only the iPhone and iPad app subscribe
}

@MainActor var failures = 0
@MainActor func check(_ condition: Bool, _ message: String, line: Int = #line) {
  if !condition {
    failures += 1
    print("FAIL line \(line): \(message)")
  }
}

let iPhone = DictionaryMerge.Source(device: "iPhone17,1", app: "keyboard")
let mac = DictionaryMerge.Source(device: "Mac16,7", app: "file")

@MainActor func fixture(_ text: String?, cloud: MemoryCloud?) throws -> (DictionarySync, URL, UserDefaults) {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-sync-tests-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  let file = folder.appendingPathComponent("dictionary.txt")
  if let text { try text.write(to: file, atomically: true, encoding: .utf8) }
  // one fixed suite, emptied for each test, so no run leaves a preferences file behind per test
  let defaults = UserDefaults(suiteName: "v2t-dictionary-sync-tests")!
  defaults.removePersistentDomain(forName: "v2t-dictionary-sync-tests")
  return (DictionarySync(file: file, cloud: cloud, device: "Mac16,7", defaults: defaults), file, defaults)
}

func text(_ file: URL) -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "<missing>" }
@MainActor func state(_ sync: DictionarySync) -> DictionaryMerge.Records? {
  (try? Data(contentsOf: sync.stateFile)).flatMap { try? JSONDecoder().decode(DictionarySync.State.self, from: $0) }?.records
}
func modified(_ file: URL) -> Date { try! file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate! }
func setModified(_ file: URL, _ date: Date) { try! FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path) }

@MainActor func firstSyncUploadsTheFileAndDownloadsIPhoneEntries() async throws {
  let cloud = MemoryCloud()
  let edited = Date(timeIntervalSince1970: 1_800_000_000)
  cloud.entries = ["term:fluide": .init(line: "Fluide", time: edited, source: iPhone)]
  let (sync, file, _) = try fixture("# mine\nClaude\nv two t => v2t\n", cloud: cloud)

  await sync.sync().value

  check(text(file) == "# mine\nClaude\nv two t => v2t\nFluide\n", "the iPhone's entry is added at the end: \(text(file))")
  // the Mac's entries predate its first sync, so they go up as older than any change made anywhere
  check(cloud.saves == [[
    "term:claude": .init(line: "Claude", time: .distantPast),
    "replace:v two t": .init(line: "v two t => v2t", time: .distantPast),
  ]], "the file's entries go up unversioned: \(cloud.saves)")
  check(state(sync) == cloud.entries, "the sync state is what iCloud now holds")
  check(cloud.learnedSaves == 0, "the learned words are never written from the Mac")
  check(sync.status != .syncing && { if case .synced = sync.status { return true }; return false }(), "synced: \(sync.status)")
  let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
  check(mode == 0o600, "the merged file stays readable by this user only: \(String(mode ?? 0, radix: 8))")
}

@MainActor func anEditToTheFileGoesUpDatedByTheFileWithTheMacAsSource() async throws {
  let cloud = MemoryCloud()
  let (sync, file, _) = try fixture("Claude\nmarimo\n", cloud: cloud)
  await sync.sync().value
  cloud.saves = []

  // as an agent or `v2t dictionary add` would: an entry added, one edited into a replacement, one deleted
  try "Claude => Claude Code\nFluide\n".write(to: file, atomically: false, encoding: .utf8)
  let edited = Date(timeIntervalSince1970: 1_900_000_000)
  setModified(file, edited)
  await sync.sync().value

  check(cloud.saves == [[
    "replace:claude": .init(line: "Claude => Claude Code", time: edited, source: mac),
    "term:claude": .init(line: nil, time: edited, source: mac),
    "term:marimo": .init(line: nil, time: edited, source: mac),
    "term:fluide": .init(line: "Fluide", time: edited, source: mac),
  ]], "each changed entry goes up at the file's date, a deletion as a tombstone: \(cloud.saves)")
  check(text(file) == "Claude => Claude Code\nFluide\n", "the file is left as edited: \(text(file))")
}

@MainActor func aNewerChangeFromTheIPhoneWinsOverAnOlderEditOnTheMac() async throws {
  let cloud = MemoryCloud()
  let (sync, file, _) = try fixture("Claude\n", cloud: cloud)
  await sync.sync().value

  try "Claud\n".write(to: file, atomically: false, encoding: .utf8)
  setModified(file, Date(timeIntervalSince1970: 1_800_000_000))
  // the iPhone deleted the entry after the Mac's edit
  cloud.entries["term:claude"] = .init(line: nil, time: Date(timeIntervalSince1970: 1_900_000_000), source: iPhone)
  cloud.entries["term:claud"] = .init(line: nil, time: Date(timeIntervalSince1970: 1_900_000_000), source: iPhone)
  await sync.sync().value

  check(text(file) == "\n", "the later deletion wins: \(text(file).debugDescription)")
}

@MainActor func aFileEditedWhileICloudIsFetchedIsMergedNotOverwritten() async throws {
  let cloud = MemoryCloud()
  let (sync, file, _) = try fixture("Claude\n", cloud: cloud)
  await sync.sync().value
  cloud.entries["term:fluide"] = .init(line: "Fluide", time: Date(timeIntervalSince1970: 1_900_000_000), source: iPhone)
  var edits = 0
  // an agent writes the file while the sync fetches
  cloud.onFetch = {
    edits += 1
    if edits == 1 { try? "Claude\nmarimo\n".write(to: file, atomically: false, encoding: .utf8) }
  }

  await sync.sync().value

  check(Set(text(file).split(separator: "\n")) == ["Claude", "marimo", "Fluide"], "both edits are kept: \(text(file))")
  check(cloud.entries["term:marimo"]?.line == "marimo", "the agent's entry went up")
}

@MainActor func aDownloadIsNeverReadBackAsAMacEdit() async throws {
  let cloud = MemoryCloud()
  let (sync, file, _) = try fixture("Claude\nmarimo\n", cloud: cloud)
  await sync.sync().value
  // the iPhone deletes Claude
  cloud.entries["term:claude"] = .init(line: nil, time: Date(timeIntervalSince1970: 1_900_000_000), source: iPhone)
  await sync.sync().value
  check(text(file) == "marimo\n", "the deletion arrived: \(text(file).debugDescription)")
  cloud.saves = []

  // the download, written, then touched later (a backup restore, a sync tool): still not an edit
  setModified(file, Date(timeIntervalSince1970: 2_100_000_000))
  await sync.sync().value
  check(cloud.saves.isEmpty, "nothing goes up: \(cloud.saves)")

  // the download's write lost after the state was saved (a crash, a refused write): the old line, newer on disk,
  // is that sync's own unwritten work, not an edit that could beat the iPhone
  try "Claude\nmarimo\n".write(to: file, atomically: false, encoding: .utf8)
  setModified(file, Date(timeIntervalSince1970: 2_200_000_000))
  var saved = try JSONDecoder().decode(DictionarySync.State.self, from: Data(contentsOf: sync.stateFile))
  saved.before = ["term:claude": "Claude", "term:marimo": "marimo"]
  try JSONEncoder().encode(saved).write(to: sync.stateFile)
  await sync.sync().value
  check(cloud.saves.isEmpty, "the old line does not go up: \(cloud.saves)")
  check(text(file) == "marimo\n", "the download is written again: \(text(file).debugDescription)")
  check(cloud.entries["term:claude"]?.line == nil, "iCloud keeps the deletion")

  // an edit after all that is still seen
  try "marimo\nFluide\n".write(to: file, atomically: false, encoding: .utf8)
  await sync.sync().value
  check(cloud.entries["term:fluide"]?.source == mac, "a real edit goes up")
}

@MainActor func replacementsApplyInTheMacsOrder() throws {
  // "á" written as "a" and a combining accent: two scalars, as Python's len counts it, so "á b" is the longer heard
  // side; tests/test_smoke.py checks the Mac gives the same text for these lines
  let (_, file, _) = try fixture("b cd => Y\na\u{301} b => X\n", cloud: nil)
  let dictionary = PersonalDictionary(file: file, writer: "app")

  check(dictionary.applyReplacements("a\u{301} b cd") == "X cd", "as on the Mac: \(dictionary.applyReplacements("a\u{301} b cd"))")
}

@MainActor func aWordDeletedJustAfterItsDownloadIsDeletedEverywhere() async throws {
  let cloud = MemoryCloud()
  let (sync, file, _) = try fixture("Claude\n", cloud: cloud)
  await sync.sync().value
  cloud.entries["term:fluide"] = .init(line: "Fluide", time: Date(timeIntervalSince1970: 1_800_000_000), source: iPhone)
  await sync.sync().value
  check(text(file) == "Claude\nFluide\n", "downloaded: \(text(file).debugDescription)")

  // deleted on the Mac before the next sync, with another word added in the same save
  try "Claude\nmarimo\n".write(to: file, atomically: false, encoding: .utf8)
  setModified(file, Date(timeIntervalSince1970: 1_900_000_000))
  await sync.sync().value

  check(cloud.entries["term:fluide"] == .init(line: nil, time: Date(timeIntervalSince1970: 1_900_000_000), source: mac), "the deletion goes up: \(String(describing: cloud.entries["term:fluide"]))")
  check(text(file) == "Claude\nmarimo\n", "and stays: \(text(file).debugDescription)")
}

@MainActor func turnedOffWhileTheAccountIsCheckedNothingIsFetched() async throws {
  let cloud = MemoryCloud()
  cloud.onFetch = { check(false, "fetched after sync was turned off") }
  let (sync, _, defaults) = try fixture("Claude\n", cloud: cloud)
  cloud.onAccount = { defaults.set(false, forKey: DictionarySync.enabledKey) }

  await sync.sync().value

  check(sync.status == .off, "off: \(sync.status)")
}

@MainActor func aSymlinkedDictionaryStaysALinkAndItsTargetSyncs() async throws {
  let cloud = MemoryCloud()
  let (sync, link, _) = try fixture(nil, cloud: cloud)
  let target = link.deletingLastPathComponent().appendingPathComponent("dotfiles-dictionary.txt")
  try "Claude\n".write(to: target, atomically: true, encoding: .utf8)
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
  await sync.sync().value
  cloud.entries["term:fluide"] = .init(line: "Fluide", time: Date(timeIntervalSince1970: 1_800_000_000), source: iPhone)

  await sync.sync().value
  try "Claude\nFluide\nmarimo\n".write(to: target, atomically: false, encoding: .utf8)
  await sync.sync().value

  let kind = try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType
  check(kind == .typeSymbolicLink, "still a link: \(String(describing: kind))")
  check(text(target) == "Claude\nFluide\nmarimo\n", "the target took the download: \(text(target).debugDescription)")
  check(cloud.entries["term:marimo"]?.line == "marimo", "an edit to the target goes up")
}

@MainActor func syncsRequestedDuringASlowSyncJoinOneFollowUp() async throws {
  let cloud = MemoryCloud()
  let (sync, _, _) = try fixture("Claude\n", cloud: cloud)
  var release: CheckedContinuation<Void, Never>?
  var held = false
  cloud.hold = { if !held { held = true; await withCheckedContinuation { release = $0 } } }

  let first = sync.sync()
  while release == nil { await Task.yield() }  // the first sync is now waiting on iCloud
  let requests = (0..<150).map { _ in sync.sync() }  // a ten-minute stall's worth of 2-second polls
  release!.resume()
  await first.value
  for r in requests { await r.value }

  check(cloud.fetches == 2, "the stalled sync and one follow-up: \(cloud.fetches) fetches")
}

@MainActor func anEditInTheSameSecondAndSizeIsStillSeen() async throws {
  let cloud = MemoryCloud()
  let (sync, file, _) = try fixture("Claude\n", cloud: cloud)
  await sync.sync().value
  _ = FileStamp(file)  // a stamp read before the edit, as the poll does
  let before = modified(file)

  try "marimo\n".write(to: file, atomically: true, encoding: .utf8)  // same size, a new file in place
  setModified(file, before)

  check(sync.look() == nil, "the change is seen")
  guard let settled = sync.look() else { check(false, "the replaced file starts a sync"); return }
  await settled.value
  check(cloud.entries["term:marimo"]?.line == "marimo", "the replaced file synced: \(cloud.entries.keys.sorted())")
}

@MainActor func aDownloadWaitsForVTwoTDictionaryAddsReadModifyWrite() async throws {
  let cloud = MemoryCloud()
  let (sync, file, _) = try fixture("Claude\n", cloud: cloud)
  await sync.sync().value
  // added on the iPhone before the CLI's write, so a lost download reads as a later Mac deletion
  cloud.entries["term:fluide"] = .init(line: "Fluide", time: Date(timeIntervalSince1970: 1_000_000_000), source: iPhone)

  // as `v2t dictionary add marimo` does under config.dictionary_lock: read, a pause, write what it read plus its word
  let held = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
  let lock = sync.lockFile, path = file
  Thread.detachNewThread {
    try? DictionarySync.locked(lock) {
      held.signal()
      let before = (try? String(contentsOf: path, encoding: .utf8)) ?? ""
      Thread.sleep(forTimeInterval: 0.3)
      try? (before + "marimo\n").write(to: path, atomically: true, encoding: .utf8)
    }
    done.signal()
  }
  held.wait()
  await sync.sync().value  // waits for the lock, then merges the download into the CLI's text
  done.wait()
  await sync.sync().value

  check(Set(text(file).split(separator: "\n")) == ["Claude", "Fluide", "marimo"], "both kept: \(text(file).debugDescription)")
  check(cloud.entries["term:fluide"]?.line == "Fluide", "the download was not deleted everywhere: \(String(describing: cloud.entries["term:fluide"]))")
}

@MainActor func writeRefusesWhenTheFileChangedSinceItWasRead() throws {
  let (_, file, _) = try fixture("Claude\n", cloud: MemoryCloud())

  let refused = try DictionarySync.write("Fluide\n", to: file, ifStill: "something else\n")
  let written = try DictionarySync.write("Fluide\n", to: file, ifStill: "Claude\n")

  check(!refused && written, "refused \(refused), written \(written)")
  check(text(file) == "Fluide\n", "only the matching write lands: \(text(file))")
  let leftovers = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).filter { $0.hasPrefix(".") }
  check(leftovers.isEmpty, "no temporary file is left: \(leftovers)")
}

@MainActor func aMissingFileIsAnEmptyDictionaryAndGetsTheIPhoneEntries() async throws {
  let cloud = MemoryCloud()
  cloud.entries = ["term:fluide": .init(line: "Fluide", time: Date(timeIntervalSince1970: 1_800_000_000), source: iPhone)]
  let (sync, file, _) = try fixture(nil, cloud: cloud)

  await sync.sync().value

  check(text(file) == "Fluide\n", "created with the entry: \(text(file))")
  check(cloud.saves.isEmpty, "nothing to upload: \(cloud.saves)")
}

@MainActor func aBuildWithoutCloudKitNeverSyncs() async throws {
  let (sync, file, defaults) = try fixture("Claude\n", cloud: nil)

  sync.enabled = true
  check(sync.start() == nil, "start does nothing")
  await sync.sync().value

  check(sync.status == .unavailable, "unavailable: \(sync.status)")
  check(text(file) == "Claude\n" && !FileManager.default.fileExists(atPath: sync.stateFile.path), "the file is untouched")
  check(defaults.object(forKey: DictionarySync.enabledKey) as? Bool == true, "the switch is still kept")
}

@MainActor func offOrWithoutAnAccountNothingIsReadOrWritten() async throws {
  let cloud = MemoryCloud()
  cloud.onFetch = { check(false, "fetched while it should not") }
  let (sync, file, _) = try fixture("Claude\n", cloud: cloud)

  sync.enabled = false
  await sync.sync().value
  check(sync.status == .off, "off: \(sync.status)")

  cloud.account = false
  sync.enabled = true
  await sync.sync().value
  check(sync.status == .waitingForICloud, "waiting: \(sync.status)")
  check(cloud.saves.isEmpty && text(file) == "Claude\n" && !FileManager.default.fileExists(atPath: sync.stateFile.path), "nothing written")
}

@MainActor func anEntryOverTheRecordLimitStopsTheSync() async throws {
  let cloud = MemoryCloud()
  let (sync, file, _) = try fixture(String(repeating: "x", count: CloudKitDictionary.recordLimit) + "\n", cloud: cloud)

  await sync.sync().value

  check({ if case .tooLarge = sync.status { return true }; return false }(), "too large: \(sync.status)")
  check(cloud.saves.isEmpty && !FileManager.default.fileExists(atPath: sync.stateFile.path), "nothing written")
  _ = file
}

@MainActor func aChangeToTheFileSyncsOnceItHasSettled() async throws {
  let cloud = MemoryCloud()
  let (sync, file, _) = try fixture("Claude\n", cloud: cloud)
  await sync.sync().value
  var count = 0
  cloud.onFetch = { count += 1 }
  let now = Date()

  check(sync.look(now: now) == nil, "nothing changed and a fetch is not due")
  try "Claude\nFluide\n".write(to: file, atomically: false, encoding: .utf8)
  setModified(file, now.addingTimeInterval(5))
  check(sync.look(now: now) == nil, "the change is seen, but may still be being written")
  check(count == 0, "nothing fetched yet")

  guard let settled = sync.look(now: now) else { check(false, "the settled change starts a sync"); return }
  await settled.value
  check(count == 1 && cloud.entries["term:fluide"]?.line == "Fluide", "the settled change synced: \(count)")

  count = 0
  check(sync.look(now: now) == nil, "settled and synced: nothing more")
  guard let due = sync.look(now: now.addingTimeInterval(DictionarySync.fetchInterval + 1)) else { check(false, "a due fetch starts a sync"); return }
  await due.value
  check(count == 1, "the due fetch ran: \(count)")
}

@main struct DictionarySyncTests {
  @MainActor static func main() async throws {
    let tests: [(String, @MainActor () async throws -> Void)] = [
      ("first sync uploads the file and downloads iPhone entries", firstSyncUploadsTheFileAndDownloadsIPhoneEntries),
      ("an edit goes up dated by the file, from the Mac", anEditToTheFileGoesUpDatedByTheFileWithTheMacAsSource),
      ("a newer iPhone change wins over an older Mac edit", aNewerChangeFromTheIPhoneWinsOverAnOlderEditOnTheMac),
      ("a file edited while iCloud is fetched is merged, not overwritten", aFileEditedWhileICloudIsFetchedIsMergedNotOverwritten),
      ("a download is never read back as a Mac edit", aDownloadIsNeverReadBackAsAMacEdit),
      ("replacements apply in the Mac's order", { try replacementsApplyInTheMacsOrder() }),
      ("a word deleted just after its download is deleted everywhere", aWordDeletedJustAfterItsDownloadIsDeletedEverywhere),
      ("turned off while the account is checked, nothing is fetched", turnedOffWhileTheAccountIsCheckedNothingIsFetched),
      ("a symlinked dictionary stays a link and its target syncs", aSymlinkedDictionaryStaysALinkAndItsTargetSyncs),
      ("syncs requested during a slow sync join one follow-up", syncsRequestedDuringASlowSyncJoinOneFollowUp),
      ("an edit in the same second and size is still seen", anEditInTheSameSecondAndSizeIsStillSeen),
      ("a download waits for v2t dictionary add's read-modify-write", aDownloadWaitsForVTwoTDictionaryAddsReadModifyWrite),
      ("write refuses when the file changed", { try writeRefusesWhenTheFileChangedSinceItWasRead() }),
      ("a missing file gets the iPhone's entries", aMissingFileIsAnEmptyDictionaryAndGetsTheIPhoneEntries),
      ("a build without CloudKit never syncs", aBuildWithoutCloudKitNeverSyncs),
      ("off or without an account nothing is read or written", offOrWithoutAnAccountNothingIsReadOrWritten),
      ("an entry over the record limit stops the sync", anEntryOverTheRecordLimitStopsTheSync),
      ("a change to the file syncs once settled", aChangeToTheFileSyncsOnceItHasSettled),
    ]
    for (name, test) in tests {
      let before = failures
      try await test()
      print(failures == before ? "ok   \(name)" : "FAIL \(name)")
    }
    print(failures == 0 ? "all \(tests.count) passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
  }
}
