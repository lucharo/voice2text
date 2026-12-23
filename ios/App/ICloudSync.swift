import CloudKit
import Foundation
import UIKit

/// Syncs the dictionary's entries and the keyboard's learned words with the user's other iPhones and iPads (and the
/// entries with the Mac menu app, v2t/native/DictionarySync.swift),
/// through the user's private iCloud database, with the words in encrypted fields (`CloudKitDictionary`). Only
/// the app syncs: the keyboard keeps reading and writing the App Group, and what it adds while the app is closed
/// goes up at the next sync. Runs at launch, on return to the foreground, when the iCloud account changes, after
/// the app edits the dictionary, and when iCloud says the dictionary changed there: a silent push from a CloudKit
/// subscription (`CloudKitDictionary.subscription`), which wakes or launches the app in the background, so a word
/// added on the Mac or another device reaches this keyboard without anyone opening v2t. iOS delivers those pushes
/// when it chooses, and "does not automatically launch your app if the user has force-quit it"
/// (https://developer.apple.com/documentation/uikit/uiapplicationdelegate/application(_:didreceiveremotenotification:fetchcompletionhandler:)).
@MainActor final class ICloudSync: ObservableObject {
  enum Status: Equatable {
    case off, synced
    /// No iCloud account on the device: nothing is read or written until there is one.
    case waitingForICloud
    /// One record (an entry, or the learned words) would take this many bytes, over Apple's 1 MB per record:
    /// nothing was written.
    case tooLarge(bytes: Int)
    case failed(String)
  }

  @Published private(set) var status: Status
  /// When a sync last finished without an error, kept across launches.
  @Published private(set) var lastSynced: Date?
  /// A sync is fetching or uploading now.
  @Published private(set) var syncing = false
  /// Syncs started and not yet finished.
  private var queued = 0
  let dictionary: PersonalDictionary
  let settings: Settings
  private let cloud: DictionaryCloud
  private let device: String
  /// Tells an open keyboard that a sync wrote downloaded entries or learned words (`DictationChannel.dictionarySynced`).
  private let wrote: @MainActor () -> Void
  private let now: () -> Date
  private var observers: [NSObjectProtocol] = []
  /// Nothing syncs before `start`, so a launch that skips it (UI tests) never touches iCloud.
  private var started = false
  /// The latest sync; each one waits for the one before, so two never interleave.
  private var running: Task<Void, Never>?
  /// Counts iCloud account changes; `subscribedAccount` is the count when the subscription was last saved. Saved
  /// once per launch and again after an account change, rather than once per install: a new account, or the app's
  /// data deleted in Settings › iCloud, has no subscription, and a flag kept across launches could not tell.
  private var account = 0
  private var subscribedAccount: Int?
  /// Counts the syncs' writes to this device's dictionary and learned words, so a push can say whether it brought
  /// anything.
  private var changes = 0

  /// `device` is the hardware model ("iPhone17,1"), which needs no permission; the name the user gave the device
  /// needs an entitlement since iOS 16 (https://developer.apple.com/documentation/uikit/uidevice/name).
  init(dictionary: PersonalDictionary, settings: Settings = .shared, cloud: DictionaryCloud? = nil,
       device: String = Recommendation.Device.current.model,
       wrote: @escaping @MainActor () -> Void = { DictationChannel.post(DictationChannel.dictionarySynced) },
       now: @escaping () -> Date = Date.init) {
    self.dictionary = dictionary
    self.settings = settings
    self.cloud = cloud ?? CloudKitDictionary()
    self.device = device
    self.wrote = wrote
    self.now = now
    status = settings.iCloudSyncEnabled ? .synced : .off
    lastSynced = settings.iCloudLastSynced
  }

  /// The sync state kept next to the dictionary, in the App Group: each entry's last synced record, deletions
  /// included. Written only inside the dictionary's transaction, so it always matches the file.
  var stateFile: URL { dictionary.file.deletingPathExtension().appendingPathExtension("sync.json") }

  var enabled: Bool {
    get { settings.iCloudSyncEnabled }
    set {
      settings.iCloudSyncEnabled = newValue
      status = newValue ? .synced : .off  // redraws the switch; the sync below then says how it went
      sync()
    }
  }

  /// Syncs now, and again on each return to the foreground and each iCloud account change.
  @discardableResult func start() -> Task<Void, Never> {
    started = true
    if observers.isEmpty {
      let center = NotificationCenter.default
      for name in [UIApplication.willEnterForegroundNotification, .CKAccountChanged] {
        observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated {
            if name == .CKAccountChanged { self?.account += 1 }
            _ = self?.sync()
          }
        })
      }
    }
    return sync()
  }

  /// Fetches what iCloud holds, merges it with this device's dictionary and learned words, writes the local side
  /// and uploads the records that changed. Off, it reads and writes nothing.
  @discardableResult func sync() -> Task<Void, Never> {
    let previous = running
    queued += 1
    let task = Task {
      await previous?.value
      syncing = started && settings.iCloudSyncEnabled
      await run()
      // one queued behind this keeps it shown
      queued -= 1
      if queued == 0 { syncing = false }
    }
    running = task
    return task
  }

  /// A silent push from iCloud: when it is the dictionary's subscription's, syncs and says whether that changed
  /// anything here. The app "has up to 30 seconds of wall-clock time to process the notification and call the
  /// specified completion handler block" (see the type's comment), so a sync still running at `deadline` reports
  /// failed and carries on when iOS next lets the app run. Starts the sync when nothing has (a launch in the
  /// background opens no window, so `start` was never called).
  func handlePush(subscriptionID: String?, deadline: Duration = .seconds(25)) async -> UIBackgroundFetchResult {
    guard subscriptionID == CloudKitDictionary.subscriptionID else { return .noData }
    let before = changes
    let task = start()
    guard await CloudKitDictionary.answer(within: deadline, or: false, { await task.value; return true }) else { return .failed }
    if case .failed = status { return .failed }
    return changes == before ? .noData : .newData
  }

  private func run() async {
    guard started else { return }
    guard settings.iCloudSyncEnabled else { status = .off; return }
    // before the first unlock after a restart iOS keeps the App Group's files unreadable, and a push can launch the
    // app then: the dictionary would read as empty, so nothing syncs until it can be read
    if FileManager.default.fileExists(atPath: dictionary.file.path()), (try? Data(contentsOf: dictionary.file)) == nil { return }
    guard await cloud.accountAvailable() else { status = .waitingForICloud; return }
    if subscribedAccount != account {
      let current = account
      // one that fails is tried again at the next sync; the sync goes on either way
      if (try? await cloud.subscribe()) != nil { subscribedAccount = current }
    }
    do {
      // a save that met a newer server record brings one more fetch and merge, so the record that won there (and
      // the learned words merged there) apply here now rather than at the next sync
      for attempt in 0..<2 {
        guard let conflicted = try await pass() else { return }
        guard settings.iCloudSyncEnabled else { status = .off; return }  // turned off during the upload
        status = .synced
        // the time is the whole sync's: a follow-up fetch that fails leaves the earlier one
        if !conflicted || attempt == 1 { markSynced(); return }
      }
    } catch {
      // turned off mid-upload: the upload stopped on purpose, and the line says Off
      status = settings.iCloudSyncEnabled ? .failed(error.localizedDescription) : .off
    }
  }

  private func markSynced() {
    let t = now()
    lastSynced = t
    settings.iCloudLastSynced = t
  }

  #if DEBUG
  /// Screenshots of the dictionary screen show each state without an iCloud account (V2T_ICLOUD_PREVIEW).
  func preview(_ status: Status, lastSynced: Date?) {
    self.status = status
    self.lastSynced = lastSynced
  }
  #endif

  /// One fetch, merge and upload. Nil when it stopped (sync turned off, a record too large), else whether the
  /// upload met a newer server record.
  private func pass() async throws -> Bool? {
    let remote = try await cloud.fetch()
    guard settings.iCloudSyncEnabled else { status = .off; return nil }  // turned off while fetching
    let upload: (entries: DictionaryMerge.Records, learned: Set<String>?)?
    let written = changes
    // told once the local writes are done (even when a later one failed), not after the upload, which may outlast
    // the time iOS gives a push
    do {
      defer { if changes != written { wrote() } }
      upload = try dictionary.transaction {
        // none on a first sync, which the merge treats apart; an unreadable one counts as none
        let synced = (try? Data(contentsOf: stateFile)).flatMap { try? JSONDecoder().decode(DictionaryMerge.Records.self, from: $0) }
        let merged = DictionaryMerge.run(text: dictionary.text, synced: synced, remote: remote.entries,
                                         changes: try dictionary.committedChanges(), device: device)
        // a record over the limit would be refused, and leaving it out would read as a deletion elsewhere
        let largest = max(merged.records.map { CloudKitDictionary.size(key: $0.key, $0.value) }.max() ?? 0,
                          CloudKitDictionary.size(learned: settings.learnedWords.union(remote.learned)))
        guard largest <= CloudKitDictionary.recordLimit else { status = .tooLarge(bytes: largest); return nil }
        // in one coordinated update the keyboard cannot interleave with; it returns any word the keyboard kept meanwhile
        let had = settings.learnedWords
        let learned = try settings.learn(remote.learned)
        if learned != had { changes += 1 }
        // the download is not a change made here
        if merged.text != dictionary.text {
          try dictionary.write(merged.text, asChanges: false)
          changes += 1
        }
        // written on a first sync even when empty, so the next sync is not a first one
        if merged.records != synced {
          let e = JSONEncoder()
          e.outputFormatting = .sortedKeys
          try e.encode(merged.records).write(to: stateFile, options: .atomic)
        }
        // the records now carry them
        if FileManager.default.fileExists(atPath: dictionary.changesFile.path()) { try FileManager.default.removeItem(at: dictionary.changesFile) }
        // only what iCloud lacks; one that fails to upload differs again at the next sync and goes then
        return (merged.records.filter { remote.entries[$0.key] != $0.value }, learned == remote.learned ? nil : learned)
      }
    }
    guard let upload else { return nil }
    guard !upload.entries.isEmpty || upload.learned != nil else { return false }
    let shared = settings
    return try await cloud.save(entries: upload.entries, learned: upload.learned, while: { shared.iCloudSyncEnabled })
  }
}
