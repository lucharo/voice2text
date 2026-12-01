import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import V2T

/// How an entry and the learned words map onto CloudKit records. Builds and reads records in memory only, so no
/// iCloud account is needed; whether CloudKit then encrypts them on the way up is Apple's part, untested here.
struct CloudKitDictionaryTests {
  let time = Date(timeIntervalSince1970: 5)
  let salt = Data(repeating: 7, count: 32)

  @Test func anEntryKeepsItsWordsInEncryptedFieldsOnly() {
    let entry = DictionaryMerge.Record(line: "ai => AI", time: time, source: .init(device: "iPhone17,1", app: "keyboard"))

    let r = CloudKitDictionary.record(key: "replace:ai", entry, onto: nil, salt: salt)

    #expect([r.recordType, r.recordID.zoneID.zoneName] == ["DictionaryEntry", "Dictionary"])
    #expect(r.encryptedValues["key"] as? String == "replace:ai")
    #expect(r.encryptedValues["line"] as? String == "ai => AI")
    #expect([r["key"], r["line"]].allSatisfy { $0 == nil })
    #expect(r["time"] as? Date == time)
    #expect([r["sourceDevice"] as? String, r["sourceApp"] as? String] == ["iPhone17,1", "keyboard"])
  }

  /// Record names are not encrypted, so they carry an HMAC of the key under the zone's salt: neither the words nor
  /// a plain hash of them, which hashing a word list would reverse.
  @Test func anEntrysRecordIsNamedByItsKeyUnderTheSalt() {
    let r = CloudKitDictionary.record(key: "term:claude", .init(line: "Claude", time: time), onto: nil, salt: salt)
    let other = CloudKitDictionary.record(key: "term:claude", .init(line: "Claude", time: time), onto: nil, salt: Data(repeating: 8, count: 32))
    let hmac = HMAC<SHA256>.authenticationCode(for: Data("term:claude".utf8), using: SymmetricKey(data: salt))

    // the unsalted SHA-256 of "term:claude", the name before the salt
    #expect(r.recordID.recordName != "entry-c20ad8da570995715dbad3cc3e30951035bc5504a3bc04110b8c5a8735bf94fb")
    #expect(r.recordID.recordName == "entry-" + hmac.map { String(format: "%02x", $0) }.joined())
    #expect(r.recordID.recordName != other.recordID.recordName)
  }

  /// The subscription wakes the app without showing anything: no alert, sound or badge, only content-available.
  @Test func theSubscriptionIsSilentAndCoversTheWholePrivateDatabase() {
    let s = CloudKitDictionary.subscription()
    let info = s.notificationInfo

    #expect(s.subscriptionID == "dictionary-changes")
    #expect(s.recordType == nil)
    #expect(info?.shouldSendContentAvailable == true)
    #expect(info?.alertBody == nil && info?.title == nil && info?.soundName == nil && info?.shouldBadge == false)
  }

  /// The first device to sync saves a random salt, only in an encrypted field.
  @MainActor @Test func theFirstSyncSavesARandomSalt() async throws {
    var sent: [CKRecord] = []

    let made = try await CloudKitDictionary.ensureSalt(while: { true }) { batch in
      sent += batch
      return Dictionary(uniqueKeysWithValues: batch.map { ($0.recordID, .success($0)) })
    }

    #expect(made.count == 32)
    #expect(sent.map(\.recordID.recordName) == ["salt"])
    #expect(sent.first?.encryptedValues["salt"] as? Data == made)
    #expect(sent.first?["salt"] == nil)
  }

  /// Another device saved its salt first: that one is used, so both name every entry the same way.
  @MainActor @Test func aSaltAnotherDeviceSavedFirstIsTheOneUsed() async throws {
    let server = CloudKitDictionary.record(salt: salt)

    let used = try await CloudKitDictionary.ensureSalt(while: { true }) { batch in
      [batch[0].recordID: .failure(CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: server]))]
    }

    #expect(used == salt)
  }

  @Test(arguments: [
    DictionaryMerge.Record(line: "Claude", time: Date(timeIntervalSince1970: 5), source: .init(device: "iPad16,3", app: "app")),
    DictionaryMerge.Record(line: nil, time: Date(timeIntervalSince1970: 5), source: .init(device: "iPhone17,1", app: "app")),
    DictionaryMerge.Record(line: "Claude", time: .distantPast, source: nil),
  ])
  func anEntryReadsBackAsItWasWritten(entry: DictionaryMerge.Record) throws {
    let r = CloudKitDictionary.record(key: "term:claude", entry, onto: nil, salt: salt)

    let back = try #require(CloudKitDictionary.entry(from: r))

    #expect(back.key == "term:claude")
    #expect(back.record == entry)
  }

  /// The account check answers within its deadline even when CloudKit does not (as in the Simulator with no account).
  @MainActor @Test func aCheckThatNeverAnswersGivesTheFallbackAtTheDeadline() async {
    let start = ContinuousClock.now

    let answer = await CloudKitDictionary.answer(within: .milliseconds(100), or: false) {
      try? await Task.sleep(for: .seconds(30))
      return true
    }

    #expect(answer == false)
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  @MainActor @Test func aCheckThatAnswersInTimeGivesItsAnswer() async {
    let answer = await CloudKitDictionary.answer(within: .seconds(30), or: false) { true }

    #expect(answer == true)
  }

  /// A conditional save that met a newer server record: the server's wins when it is later, and nothing is saved.
  @Test func aConflictWithALaterServerEntryKeepsTheServers() {
    let mine = CloudKitDictionary.record(key: "replace:ai", .init(line: "ai => A.I.", time: Date(timeIntervalSince1970: 10)), onto: nil, salt: salt)
    let server = CloudKitDictionary.record(key: "replace:ai", .init(line: "ai => Ai", time: Date(timeIntervalSince1970: 20)), onto: nil, salt: salt)

    #expect(CloudKitDictionary.resolve(mine, against: server) == nil)
  }

  /// Mine is later: its fields go onto the server's record (whose change tag the next save must carry).
  @Test func aConflictWithAnEarlierServerEntryPutsMineOnTheServersRecord() throws {
    let entry = DictionaryMerge.Record(line: nil, time: Date(timeIntervalSince1970: 30), source: .init(device: "iPhone17,1", app: "app"))
    let mine = CloudKitDictionary.record(key: "replace:ai", entry, onto: nil, salt: salt)
    let server = CloudKitDictionary.record(key: "replace:ai", .init(line: "ai => Ai", time: Date(timeIntervalSince1970: 20)), onto: nil, salt: salt)

    let resolved = try #require(CloudKitDictionary.resolve(mine, against: server))

    #expect(resolved === server)
    #expect(CloudKitDictionary.entry(from: resolved)?.record == entry)
  }

  @Test func aConflictOnLearnedWordsSavesTheirUnionOnTheServersRecord() throws {
    let server = CloudKitDictionary.record(learned: ["kian", "fluide"])

    let resolved = try #require(CloudKitDictionary.resolve(CloudKitDictionary.record(learned: ["marimo", "kian"]), against: server))

    #expect(resolved === server)
    #expect(CloudKitDictionary.learned(from: resolved) == ["fluide", "kian", "marimo"])
  }

  @Test func aConflictOnLearnedWordsTheServerAlreadyHasSavesNothing() {
    let server = CloudKitDictionary.record(learned: ["kian", "marimo"])

    #expect(CloudKitDictionary.resolve(CloudKitDictionary.record(learned: ["marimo"]), against: server) == nil)
  }

  func entries(_ n: Int) -> [CKRecord] {
    (0..<n).map { CloudKitDictionary.record(key: "term:w\($0)", .init(line: "w\($0)", time: Date(timeIntervalSince1970: 5)), onto: nil, salt: salt) }
  }

  func savedAll(_ batch: [CKRecord]) -> CloudKitDictionary.SaveResults {
    Dictionary(uniqueKeysWithValues: batch.map { ($0.recordID, .success($0)) })
  }

  /// Sync turned off while the zone request is out: no record is sent, and the upload says why it stopped.
  @MainActor @Test func turnedOffWhileTheZoneIsSavedSendsNoRecord() async {
    var on = true, sent: [Int] = []

    await #expect(throws: CancellationError.self) {
      try await CloudKitDictionary.upload(self.entries(3), while: { on }, prepare: { on = false },
                                          modify: { sent.append($0.count); return self.savedAll($0) }, saved: { _, _ in })
    }

    #expect(sent == [])
  }

  /// Sync turned off during the first of two operations (401 records, 400 at most each): the second never goes.
  @MainActor @Test func turnedOffDuringOneOperationSendsNoLaterOne() async {
    var on = true, sent: [Int] = []

    await #expect(throws: CancellationError.self) {
      try await CloudKitDictionary.upload(self.entries(401), while: { on }, prepare: {},
                                          modify: { sent.append($0.count); on = false; return self.savedAll($0) }, saved: { _, _ in })
    }

    #expect(sent == [400])
  }

  /// An entry another device changed since the fetch, and mine is later: mine is saved again on the server's record.
  @MainActor @Test func aConflictWhereMineIsLaterIsSavedAgainOnTheServersRecord() async throws {
    let mine = CloudKitDictionary.record(key: "replace:ai", .init(line: "ai => A.I.", time: Date(timeIntervalSince1970: 30)), onto: nil, salt: salt)
    let server = CloudKitDictionary.record(key: "replace:ai", .init(line: "ai => Ai", time: Date(timeIntervalSince1970: 20)), onto: nil, salt: salt)
    var sent: [[CKRecord]] = []

    let conflicted = try await CloudKitDictionary.upload([mine], while: { true }, prepare: {}, modify: { batch in
      sent.append(batch)
      if sent.count == 1 { return [mine.recordID: .failure(CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: server]))] }
      return self.savedAll(batch)
    }, saved: { _, _ in })

    #expect(conflicted)
    #expect(sent.count == 2)
    #expect(sent[1].first === server)
    #expect(CloudKitDictionary.entry(from: sent[1][0])?.record.line == "ai => A.I.")
  }

  /// An operation over CloudKit's limit is split in half and each half sent once.
  @MainActor @Test func anOperationOverTheLimitIsSplitInHalf() async throws {
    var sent: [Int] = []

    _ = try await CloudKitDictionary.upload(entries(4), while: { true }, prepare: {}, modify: { batch in
      sent.append(batch.count)
      if batch.count == 4 { throw CKError(.limitExceeded) }
      return self.savedAll(batch)
    }, saved: { _, _ in })

    #expect(sent == [4, 2, 2])
  }

  @Test func learnedWordsAreOneEncryptedListThatReadsBack() {
    let r = CloudKitDictionary.record(learned: ["marimo", "kian"])

    #expect([r.recordType, r.recordID.recordName] == ["LearnedWords", "learnedWords"])
    #expect(r.encryptedValues["words"] as? [String] == ["kian", "marimo"])
    #expect(r["words"] == nil)
    #expect(CloudKitDictionary.learned(from: r) == ["kian", "marimo"])
  }
}
