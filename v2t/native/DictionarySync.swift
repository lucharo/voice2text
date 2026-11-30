import AppKit
import CloudKit
import Foundation
import Security

/// Syncs `~/.v2t/dictionary.txt` with the iPhone and iPad app through the same iCloud records (#190): the user's
/// private CloudKit database, container iCloud.es.luischav.v2t, zone `Dictionary`, with the record format, the
/// merge and the conditional saves of `v2t/native/dictionary`, which the iPhone app compiles too.
///
/// What differs from the iPhone (`ios/App/ICloudSync.swift`):
/// - Nothing on the Mac notes when an entry changed: the file is edited by hand, by an agent (the `v2t-dictionary`
///   skill) or by `v2t dictionary add`, none of which write a change log. So each entry whose line differs from the
///   last sync's counts as changed when the file last changed (its modification date), by `sourceApp` "file".
///   Edits are seen within a few seconds while the app runs, and an edit made while it was closed is dated by the
///   file at the next launch.
/// - The file is watched (its date and size, every `pollInterval`), so an edit goes up without anyone opening
///   anything; iCloud is fetched every `fetchInterval`, on wake and when the iCloud account changes, since a push
///   from a CloudKit subscription would need the push entitlement.
/// - Other programs write the file without coordinating, so the merged file is written only if the file is still
///   what the merge read; otherwise the pass starts again on the new text.
/// - The Mac has no learned words: the `LearnedWords` record is never read or written here.
/// - Only a build carrying the CloudKit entitlement (the Developer ID release, with its provisioning profile) can
///   use iCloud; any other build (`v2t menubar install`, ad hoc) says so and never touches CloudKit, which would
///   end the process for a missing entitlement.
@MainActor final class DictionarySync {
  enum Status: Equatable {
    /// This build has no CloudKit entitlement.
    case unavailable
    case off
    case syncing
    case synced(Date)
    /// No iCloud account on this Mac: nothing is read or written until there is one.
    case waitingForICloud
    /// One entry would take this many bytes, over Apple's 1 MB per record: nothing was written.
    case tooLarge(bytes: Int)
    case failed(String)
  }

  private(set) var status: Status { didSet { if status != oldValue { onChange?() } } }
  /// Called on the main actor whenever `status` changes.
  var onChange: (() -> Void)?
  let file: URL
  private let cloud: DictionaryCloud?
  private let device: String
  private let defaults: UserDefaults
  private var running: Task<Void, Never>?
  private var observers: [NSObjectProtocol] = []
  private var timer: Timer?
  /// The file's date and size at the last look, and whether they had just changed then: a change syncs once the
  /// file has stayed the same for one more look, so a write in progress is not read half done.
  private var seen: FileStamp?
  private var changedAtLastLook = false
  private var lastPass = Date.distantPast

  static let enabledKey = "iCloudDictionarySync"
  /// The `sourceApp` of a change made on the Mac: the file itself, whoever edited it.
  nonisolated static let sourceApp = "file"
  static let pollInterval: TimeInterval = 2
  static let fetchInterval: TimeInterval = 300

  /// `cloud` nil means this build cannot use iCloud. `device` is the hardware model ("Mac16,7"), as the iPhone
  /// records "iPhone17,1".
  init(file: URL, cloud: DictionaryCloud?, device: String = DictionarySync.hardwareModel, defaults: UserDefaults = .standard) {
    self.file = file
    self.cloud = cloud
    self.device = device
    self.defaults = defaults
    let on = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
    status = cloud == nil ? .unavailable : on ? .syncing : .off
    seen = FileStamp(file)
  }

  /// The sync for this app: the real iCloud database when the running build is entitled to it.
  static func forThisApp(file: URL) -> DictionarySync {
    DictionarySync(file: file, cloud: cloudKitEntitled ? CloudKitDictionary() : nil)
  }

  /// Whether the running process's signature grants CloudKit. Read from the signature itself, since touching a
  /// `CKContainer` without it ends the process.
  nonisolated static var cloudKitEntitled: Bool {
    guard let task = SecTaskCreateFromSelf(nil) else { return false }
    let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil)
    return (value as? [String])?.contains("CloudKit") == true
  }

  nonisolated static var hardwareModel: String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var bytes = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("hw.model", &bytes, &size, nil, 0)
    let model = String(cString: bytes)
    return model.isEmpty ? "Mac" : model
  }

  /// On by default, as on the iPhone; off writes and reads nothing.
  var enabled: Bool {
    get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
    set {
      defaults.set(newValue, forKey: Self.enabledKey)
      guard cloud != nil else { return }
      status = newValue ? .syncing : .off
      sync()
    }
  }

  /// The sync state next to the file, as on the iPhone: each entry's last synced record, deletions included.
  var stateFile: URL { file.deletingPathExtension().appendingPathExtension("sync.json") }

  /// Syncs now, then on each change to the file, every `fetchInterval`, on wake and on an iCloud account change.
  @discardableResult func start() -> Task<Void, Never>? {
    guard cloud != nil else { return nil }
    if timer == nil {
      timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.look() }
      }
      let wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { _ = self?.sync() }
      }
      let account = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { _ = self?.sync() }
      }
      observers = [wake, account]
    }
    return sync()
  }

  /// One look at the file: a change that has settled, or a fetch that is due, starts a sync.
  func look(now: Date = Date()) {
    let stamp = FileStamp(file)
    if stamp != seen {
      seen = stamp
      changedAtLastLook = true
      return
    }
    if changedAtLastLook || now.timeIntervalSince(lastPass) >= Self.fetchInterval {
      changedAtLastLook = false
      sync()
    }
  }

  /// Fetches what iCloud holds, merges it with the file, writes the file and uploads the entries that changed.
  /// Each sync waits for the one before, so two never interleave.
  @discardableResult func sync() -> Task<Void, Never> {
    let previous = running
    let task = Task { await previous?.value; await run() }
    running = task
    return task
  }

  private func run() async {
    lastPass = Date()
    guard let cloud else { status = .unavailable; return }
    guard enabled else { status = .off; return }
    guard await cloud.accountAvailable() else { status = .waitingForICloud; return }
    status = .syncing
    do {
      // a save that met a newer record, or a file edited during the pass, brings one more fetch and merge
      for _ in 0..<3 {
        guard let again = try await pass(cloud) else { return }
        guard enabled else { status = .off; return }  // turned off during the upload
        if !again { status = .synced(Date()); return }
      }
      status = .synced(Date())
    } catch {
      status = enabled ? .failed(error.localizedDescription) : .off
    }
  }

  /// One fetch, merge, write and upload. Nil when it stopped (sync turned off, an entry too large), else whether
  /// another pass should follow (a newer record met on upload, or the file changed while merging).
  private func pass(_ cloud: DictionaryCloud) async throws -> Bool? {
    let remote = try await cloud.fetch()
    guard enabled else { status = .off; return nil }  // turned off while fetching
    let read = try Self.read(file)
    let synced = (try? Data(contentsOf: stateFile)).flatMap { try? JSONDecoder().decode(DictionaryMerge.Records.self, from: $0) }
    let merged = DictionaryMerge.run(text: read.text, synced: synced, remote: remote.entries,
                                     changes: Self.changes(text: read.text, synced: synced, time: read.modified),
                                     device: device)
    // a record over the limit would be refused, and leaving it out would read as a deletion elsewhere
    let largest = merged.records.map { CloudKitDictionary.size(key: $0.key, $0.value) }.max() ?? 0
    guard largest <= CloudKitDictionary.recordLimit else { status = .tooLarge(bytes: largest); return nil }
    if merged.text != read.text {
      // someone wrote the file since it was read: merge again from what is there now
      guard try Self.write(merged.text, to: file, ifStill: read.text) else { return true }
      seen = FileStamp(file)  // this sync's own write is not an edit to sync again
    }
    // written on a first sync even when empty, so the next sync is not a first one
    if merged.records != synced {
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      try encoder.encode(merged.records).write(to: stateFile, options: .atomic)
    }
    // only what iCloud lacks; one that fails to upload differs again at the next sync and goes then
    let upload = merged.records.filter { remote.entries[$0.key] != $0.value }
    guard !upload.isEmpty else { return false }
    return try await cloud.save(entries: upload, learned: nil, while: { [weak self] in self?.enabled ?? false })
  }

  /// The Mac's changes for `DictionaryMerge.run`: each entry whose line (nil once deleted) differs from the last
  /// sync's, dated `time`, the file's modification date. None on a first sync, which the merge treats apart.
  nonisolated static func changes(text: String, synced: DictionaryMerge.Records?, time: Date) -> [String: [PersonalDictionary.Change]] {
    guard let synced else { return [:] }
    let current = DictionaryMerge.entries(text)
    var out: [String: [PersonalDictionary.Change]] = [:]
    for key in Set(current.keys).union(synced.keys) where current[key] != synced[key]?.line {
      out[key] = [PersonalDictionary.Change(time: time, by: sourceApp, line: current[key])]
    }
    return out
  }

  /// The file's text and modification date; a missing file is empty, as a dictionary with no entries.
  nonisolated static func read(_ file: URL) throws -> (text: String, modified: Date) {
    do {
      let text = try String(contentsOf: file, encoding: .utf8)
      let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? Date()
      return (text, modified)
    } catch CocoaError.fileReadNoSuchFile {
      return ("", Date())
    }
  }

  /// Writes `text` over the file only if it still holds `expected` (a missing file counting as empty), through a
  /// private temporary file renamed into place, so a reader never sees half of it and the file stays readable by
  /// this user only, as `v2t` writes it. False when the file had changed. Another program writing between the
  /// check and the rename can still lose that write; the window is the length of one rename.
  nonisolated static func write(_ text: String, to file: URL, ifStill expected: String) throws -> Bool {
    let now = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    guard now == expected else { return false }
    let folder = file.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let temporary = folder.appendingPathComponent(".\(file.lastPathComponent).sync-\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: temporary.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
      throw CocoaError(.fileWriteUnknown)
    }
    if rename(temporary.path, file.path) != 0 {
      let code = errno
      try? FileManager.default.removeItem(at: temporary)
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    return true
  }

  /// The menu's line for `status`.
  func describe(now: Date = Date()) -> String {
    switch status {
    case .unavailable: return "iCloud sync needs the Voice2Text release (brew install --cask voice2text)"
    case .off: return "iCloud sync is off"
    case .syncing: return "Syncing with iCloud…"
    case .synced(let at):
      let formatter = DateFormatter()
      formatter.timeStyle = .short
      formatter.dateStyle = Calendar.current.isDate(at, inSameDayAs: now) ? .none : .short
      return "Synced with iCloud at \(formatter.string(from: at))"
    case .waitingForICloud: return "Sign in to iCloud to sync"
    case .tooLarge(let bytes): return "Not synced: one entry is \(bytes / 1000) KB, over iCloud's 1 MB"
    case .failed(let message): return "Not synced: \(message)"
    }
  }
}

/// A file's modification date and size, to notice a change without reading it.
struct FileStamp: Equatable {
  let modified: Date?
  let size: Int?

  init?(_ file: URL) {
    guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
    modified = values.contentModificationDate
    size = values.fileSize
  }
}
