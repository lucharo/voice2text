import CloudKit
import CryptoKit
import Foundation

/// What iCloud holds for the dictionary: each entry's record by key, and the learned words.
struct CloudContents: Equatable, Sendable {
  var entries: DictionaryMerge.Records = [:]
  var learned: Set<String> = []
}

/// Where the sync reads and writes: the user's private CloudKit database in the app, an in-memory one in tests.
@MainActor protocol DictionaryCloud: AnyObject {
  /// Whether the device has an iCloud account the private database can be used with.
  func accountAvailable() async -> Bool
  func fetch() async throws -> CloudContents
  /// Saves these entry records (the ones that changed) and, when not nil, the learned words, starting each request
  /// only while `proceed` holds (sync still on); once it does not, it throws CancellationError. True when a record
  /// had changed on the server since the fetch, so what this device holds may not be what won.
  func save(entries: DictionaryMerge.Records, learned: Set<String>?, while proceed: @escaping () -> Bool) async throws -> Bool
  /// Asks iCloud to wake the user's devices with a silent push when the dictionary changes there (the iPhone and
  /// iPad app; the Mac app does not ask).
  func subscribe() async throws
}

/// The dictionary in the user's private CloudKit database, in the container iCloud.es.luischav.v2t. What Apple
/// documents, read 12 November 2026:
/// - https://developer.apple.com/documentation/cloudkit/ckcontainer/privateclouddatabase: "Only the user can
///   access their private database, by default." "Data in the private database isn't visible in the developer
///   portal." "Data in the private database counts toward the user's iCloud storage quota."
/// - https://developer.apple.com/documentation/cloudkit/ckrecord/encryptedvalues: "CloudKit encrypts the fields'
///   values on-device before saving them to iCloud, and decrypts the values only after fetching them from the
///   server. When you enable Advanced Data Protection, the encryption keys are available exclusively to the
///   record's owner". Record names and the fields outside `encryptedValues` are not encrypted, so a record's name
///   is an HMAC of its key under a random salt kept in an encrypted field of its own record (a plain hash of a
///   short dictionary word could be reversed by hashing a word list), and its words are only ever in encrypted
///   fields.
/// - https://developer.apple.com/documentation/cloudkit/ckrecord: "the data that a record stores must not exceed
///   1 MB." (`recordLimit`)
/// - https://developer.apple.com/documentation/cloudkit/ckerror/code/limitexceeded: "400 items (records or
///   shares) per operation", "2 MB per request", and "If your app receives limitExceeded, it must split the
///   operation in half and try both requests again."
/// - https://developer.apple.com/documentation/cloudkit/ckrecordzone: records go in a custom zone, whose changes
///   can be fetched without a query index.
/// - https://developer.apple.com/documentation/cloudkit/ckmodifyrecordsoperation/recordsavepolicy/ifserverrecordunchanged:
///   "If the change tag in your local record matches the change tag of the record on the server, the save
///   operation proceeds normally. If the server record contains a newer change tag, CloudKit doesn't save the
///   record and reports a serverRecordChanged error." `.allKeys` "doesn't compare record change tags", so two
///   devices saving from one fetch could overwrite a newer entry; saves here are conditional.
/// - https://developer.apple.com/documentation/cloudkit/ckerror/code/serverrecordchanged: "When a conflict occurs,
///   your app needs to merge all changes into the record for the CKRecordChangedErrorServerRecordKey key and
///   attempt a new save using that record." `resolve` does that merge: the later entry, or the union of words.
/// - https://developer.apple.com/documentation/cloudkit/ckdatabasesubscription: "A database subscription executes
///   whenever a change occurs in a custom record zone that resides in the database where you save the
///   subscription." "When appropriate, the server excludes the device where the change originates." "Consider
///   notifications an indication of remote changes": `subscription` asks only to be woken, and the sync then
///   fetches the whole zone as it always does.
/// The record schema is written out in ios/README.md ("iCloud records").
final class CloudKitDictionary: DictionaryCloud {
  nonisolated static let containerID = "iCloud.es.luischav.v2t"
  nonisolated static let zoneID = CKRecordZone.ID(zoneName: "Dictionary")
  nonisolated static let entryType = "DictionaryEntry", learnedType = "LearnedWords"
  nonisolated static let learnedName = "learnedWords"
  nonisolated static let saltType = "DictionarySalt", saltName = "salt"
  nonisolated static let subscriptionID = "dictionary-changes"
  nonisolated static let recordLimit = 1_000_000
  nonisolated static let operationLimit = 400

  private let container = CKContainer(identifier: CloudKitDictionary.containerID)
  private var database: CKDatabase { container.privateCloudDatabase }
  /// The records as last fetched or saved, with the server's change tags the conditional saves compare.
  private var known: [CKRecord.ID: CKRecord] = [:]
  /// The entry records as last fetched or saved, by key: an entry is found by its decrypted key, not by its name.
  private var knownEntries: [String: CKRecord] = [:]
  /// The zone's salt for record names, once fetched or made.
  private var salt: Data?

  /// How long the account check may take before the sync counts the account as not there yet: CloudKit's request
  /// timeout is URLSession's `timeoutIntervalForRequest`
  /// (https://developer.apple.com/documentation/cloudkit/ckoperation/configuration-swift.class/timeoutintervalforrequest),
  /// whose "default value is `60`" (https://developer.apple.com/documentation/foundation/urlsessionconfiguration/timeoutintervalforrequest).
  /// In the Simulator with no iCloud account, `accountStatus()` gave no answer for over nine minutes.
  nonisolated static let accountDeadline = Duration.seconds(60)

  func accountAvailable() async -> Bool {
    let container = container
    return await Self.answer(within: Self.accountDeadline, or: false) { (try? await container.accountStatus()) == .available }
  }

  /// `work`'s answer, or `fallback` once `deadline` passes first; a late answer is dropped, and the work, which
  /// CloudKit gives no way to cancel, finishes on its own.
  static func answer<T: Sendable>(within deadline: Duration, or fallback: T, _ work: @escaping @Sendable () async -> T) async -> T {
    await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
      var answered = false
      let reply = { (value: T) in
        guard !answered else { return }
        answered = true
        c.resume(returning: value)
      }
      Task { reply(await work()) }
      Task { try? await Task.sleep(for: deadline); reply(fallback) }
    }
  }

  /// Every record in the zone. No change token is kept: the dictionary is small, and the merge needs all of it.
  func fetch() async throws -> CloudContents {
    var contents = CloudContents()
    known = [:]
    knownEntries = [:]
    salt = nil
    var token: CKServerChangeToken?
    var more = true
    while more {
      let changes: (modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, Error>],
                    deletions: [CKDatabase.RecordZoneChange.Deletion], changeToken: CKServerChangeToken, moreComing: Bool)
      do {
        changes = try await database.recordZoneChanges(inZoneWith: Self.zoneID, since: token)
      } catch let e as CKError where e.code == .zoneNotFound {
        return contents  // nothing saved yet: the first save creates the zone
      }
      for result in changes.modificationResultsByID.values {
        let record = try result.get().record
        known[record.recordID] = record
        if record.recordType == Self.learnedType {
          contents.learned = Self.learned(from: record)
        } else if record.recordType == Self.saltType {
          salt = Self.salt(from: record)
        } else if let (key, entry) = Self.entry(from: record) {
          contents.entries[key] = entry
          knownEntries[key] = record
        }
      }
      token = changes.changeToken
      more = changes.moreComing
    }
    return contents
  }

  func save(entries: DictionaryMerge.Records, learned: Set<String>?, while proceed: @escaping () -> Bool) async throws -> Bool {
    guard !entries.isEmpty || learned != nil else { return false }
    let database = database
    guard proceed() else { throw CancellationError() }
    _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.zoneID)], deleting: [])
    // the salt before any entry is named: a new entry's name depends on it
    let salt: Data
    if let known = self.salt {
      salt = known
    } else {
      salt = try await Self.ensureSalt(while: proceed) {
        try await database.modifyRecords(saving: $0, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false).saveResults
      }
      self.salt = salt
    }
    var records = entries.map { Self.record(key: $0.key, $0.value, onto: knownEntries[$0.key], salt: salt) }
    if let learned { records.append(Self.record(learned: learned, onto: known[Self.learnedID])) }
    return try await Self.upload(
      records, while: proceed, prepare: {},
      modify: { try await database.modifyRecords(saving: $0, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false).saveResults },
      saved: { [weak self] id, record in
        self?.known[id] = record
        if let (key, _) = Self.entry(from: record) { self?.knownEntries[key] = record }
      })
  }

  func subscribe() async throws {
    let s = Self.subscription()
    _ = try await database.modifySubscriptions(saving: [s], deleting: []).saveResults[s.subscriptionID]?.get()
  }

  /// A subscription to the whole private database rather than to the `Dictionary` zone, which does not exist until
  /// the first save: "The only exception to this is the default record zone in the user's private database, which
  /// doesn't participate in database subscriptions", and the dictionary is the only custom zone. Saving it again
  /// under the same ID replaces it. Silent: no alert, sound or badge, only `shouldSendContentAvailable`, which
  /// "causes the system to wake or launch an app that isn't currently running"
  /// (https://developer.apple.com/documentation/cloudkit/cksubscription/notificationinfo-swift.class/shouldsendcontentavailable).
  nonisolated static func subscription() -> CKDatabaseSubscription {
    let s = CKDatabaseSubscription(subscriptionID: subscriptionID)
    let info = CKSubscription.NotificationInfo()
    info.shouldSendContentAvailable = true
    s.notificationInfo = info
    return s
  }

  /// Makes the zone's salt: 32 random bytes in an encrypted field of the `salt` record, saved only if no device has
  /// saved one yet. When another device got there first, its salt is the one used, so every device names an entry
  /// the same way.
  static func ensureSalt(while proceed: () -> Bool, modify: ([CKRecord]) async throws -> SaveResults) async throws -> Data {
    guard proceed() else { throw CancellationError() }
    let mine = record(salt: Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
    switch try await modify([mine])[mine.recordID] {
    case .success(let saved)?: if let s = salt(from: saved) { return s }
    case .failure(let e as CKError)? where e.code == .serverRecordChanged:
      if let server = e.serverRecord, let s = salt(from: server) { return s }
    case .failure(let e)?: throw e
    case nil: break
    }
    throw CKError(.internalError)
  }

  typealias SaveResults = [CKRecord.ID: Result<CKRecord, Error>]

  /// The upload, with CloudKit's two calls passed in: the zone (`prepare`), then the records in operations of at
  /// most `operationLimit`, each saved only over the server version it was based on. A record another device
  /// changed meanwhile is merged with that version and saved again, unless that version already wins. No request
  /// starts once `proceed` fails (sync turned off): one already sent may finish, nothing new goes. True when a
  /// record had changed on the server.
  static func upload(_ records: [CKRecord], while proceed: @escaping () -> Bool, prepare: () async throws -> Void,
                     modify: @escaping ([CKRecord]) async throws -> SaveResults,
                     saved: @escaping (CKRecord.ID, CKRecord) -> Void) async throws -> Bool {
    func send(_ batch: [CKRecord]) async throws -> Bool {
      guard proceed() else { throw CancellationError() }
      let results: SaveResults
      do {
        results = try await modify(batch)
      } catch let e as CKError where e.code == .limitExceeded && batch.count > 1 {
        let first = try await send(Array(batch[..<(batch.count / 2)]))
        let second = try await send(Array(batch[(batch.count / 2)...]))
        return first || second
      }
      var again: [CKRecord] = [], conflicted = false
      for (id, result) in results {
        switch result {
        case .success(let record): saved(id, record)
        case .failure(let e as CKError) where e.code == .serverRecordChanged:
          guard let server = e.serverRecord, let mine = batch.first(where: { $0.recordID == id }) else { throw e }
          saved(id, server)
          conflicted = true
          if let merged = resolve(mine, against: server) { again.append(merged) }
        case .failure(let e): throw e
        }
      }
      if !again.isEmpty { _ = try await send(again) }
      return conflicted
    }
    guard proceed() else { throw CancellationError() }
    try await prepare()
    var conflicted = false
    for start in stride(from: 0, to: records.count, by: operationLimit) {
      if try await send(Array(records[start..<min(start + operationLimit, records.count)])) { conflicted = true }
    }
    return conflicted
  }

  /// `mine` merged into the server's newer version of the same record, or nil when the server's version already
  /// wins: for an entry the later record (as `DictionaryMerge.merge` picks), for the learned words their union.
  nonisolated static func resolve(_ mine: CKRecord, against server: CKRecord) -> CKRecord? {
    if mine.recordType == learnedType {
      let all = learned(from: server).union(learned(from: mine))
      return all == learned(from: server) ? nil : record(learned: all, onto: server)
    }
    guard let (key, ours) = entry(from: mine) else { return nil }
    guard let (_, theirs) = entry(from: server) else { return record(key: key, ours, onto: server, salt: nil) }
    let winner = DictionaryMerge.merge([key: ours], [key: theirs])[key]!
    return winner == theirs ? nil : record(key: key, winner, onto: server, salt: nil)
  }

  // MARK: Records

  /// The record's name: an HMAC of the key under the zone's salt, since record names are not encrypted and a key
  /// holds the entry's words. Without the salt, knowing a word is not enough to find or name its record.
  nonisolated static func recordName(key: String, salt: Data) -> String {
    "entry-" + HMAC<SHA256>.authenticationCode(for: Data(key.utf8), using: SymmetricKey(data: salt)).map { String(format: "%02x", $0) }.joined()
  }

  nonisolated static func recordID(key: String, salt: Data) -> CKRecord.ID { CKRecord.ID(recordName: recordName(key: key, salt: salt), zoneID: zoneID) }
  nonisolated static let learnedID = CKRecord.ID(recordName: learnedName, zoneID: zoneID)
  nonisolated static let saltID = CKRecord.ID(recordName: saltName, zoneID: zoneID)

  /// The entry's fields, written onto `base` (a fetched record, keeping its change tag) or a new record named under
  /// `salt`.
  nonisolated static func record(key: String, _ entry: DictionaryMerge.Record, onto base: CKRecord?, salt: Data?) -> CKRecord {
    precondition(base != nil || salt != nil, "a new entry record needs the salt to be named")
    let r = base ?? CKRecord(recordType: entryType, recordID: recordID(key: key, salt: salt!))
    r.encryptedValues["key"] = key
    r.encryptedValues["line"] = entry.line
    r["time"] = entry.time
    r["sourceDevice"] = entry.source?.device
    r["sourceApp"] = entry.source?.app
    return r
  }

  nonisolated static func entry(from r: CKRecord) -> (key: String, record: DictionaryMerge.Record)? {
    guard r.recordType == entryType, let key = r.encryptedValues["key"] as? String, let time = r["time"] as? Date else { return nil }
    let source = (r["sourceDevice"] as? String).flatMap { device in
      (r["sourceApp"] as? String).map { DictionaryMerge.Source(device: device, app: $0) }
    }
    return (key, DictionaryMerge.Record(line: r.encryptedValues["line"] as? String, time: time, source: source))
  }

  nonisolated static func record(learned: Set<String>, onto base: CKRecord? = nil) -> CKRecord {
    let r = base ?? CKRecord(recordType: learnedType, recordID: learnedID)
    r.encryptedValues["words"] = learned.sorted()
    return r
  }

  nonisolated static func learned(from r: CKRecord) -> Set<String> {
    Set(r.encryptedValues["words"] as? [String] ?? [])
  }

  nonisolated static func record(salt: Data) -> CKRecord {
    let r = CKRecord(recordType: saltType, recordID: saltID)
    r.encryptedValues["salt"] = salt
    return r
  }

  nonisolated static func salt(from r: CKRecord) -> Data? {
    (r.encryptedValues["salt"] as? Data).flatMap { $0.count == 32 ? $0 : nil }
  }

  /// The bytes of a record's own text, which is what counts against `recordLimit` here; Apple does not say how it
  /// counts encryption's overhead.
  nonisolated static func size(key: String, _ entry: DictionaryMerge.Record) -> Int {
    key.utf8.count + (entry.line?.utf8.count ?? 0) + (entry.source.map { $0.device.utf8.count + $0.app.utf8.count } ?? 0) + 8
  }

  nonisolated static func size(learned: Set<String>) -> Int { learned.reduce(0) { $0 + $1.utf8.count } }
}
