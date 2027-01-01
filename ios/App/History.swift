import Foundation
import UIKit

/// Past dictations, newest first, saved as one JSON file. A missing file or one that does not decode starts an
/// empty history rather than failing the launch; one that does not decode is kept beside it for inspection.
///
/// The file is written with complete file protection, so iOS keeps it unreadable while the device is locked, and
/// iCloud's silent push can launch the app then (ICloudSync). A file that exists but cannot be read yet is not an
/// empty history: it is read again when protected data becomes available, and nothing is saved over it before.
@MainActor final class History: ObservableObject {
  @Published private(set) var items: [Dictation] = []
  let file: URL
  /// False while the file exists but could not be read.
  private(set) var loaded = false
  private var unlockObserver: NSObjectProtocol?
  /// Dictations the app is recording or transcribing now: their recordings are not unfinished ones to take.
  var underWay: Set<Dictation.ID> = []
  /// Recordings whose text is in `items` but maybe not on disk yet: deleted at the next save that works.
  private var transcribed: [String] = []

  /// The keyboard's dictations waiting to join History (#243); nil for a History of its own (UI tests' seeded one),
  /// which never takes the real ones.
  let inbox: URL?
  /// Where unfinished dictations' recordings wait (`UnfinishedAudio`, #273); nil for a History of its own.
  let audio: URL?
  /// The App Group copy of the newest dictations the keyboard shows (`RecentDictations`, #278); nil writes none.
  let recent: URL?
  private var keptObserver: DarwinObserver?

  init(file: URL = History.defaultFile, inbox: URL? = nil, audio: URL? = nil, recent: URL? = nil) {
    self.file = file
    self.inbox = inbox
    self.audio = audio
    self.recent = recent
    load()
    if inbox != nil {
      // a dictation the keyboard finishes while v2t is in front (its Try it field) joins at once
      keptObserver = DictationChannel.observe(KeyboardDictationInbox.kept) { [weak self] in self?.takeKeyboardDictations() }
    }
    unlockObserver = NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.unlocked() }
    }
  }

  /// Reads the file, unless it was read already.
  func load() {
    guard !loaded else { return }
    guard FileManager.default.fileExists(atPath: file.path) else {
      loaded = true
      RecentDictations.write([], to: recent)  // no History, so no copy for the keyboard (one a test left, say)
      return
    }
    guard let data = try? Data(contentsOf: file) else { return }  // locked: tried again on unlock and before a save
    loaded = true
    do {
      items = try JSONDecoder.v2t.decode([Dictation].self, from: data)
    } catch {
      try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable"))
    }
    RecentDictations.write(items, to: recent)  // a copy from an earlier version, or one a failed write left stale
  }

  /// The dictations with text: an unfinished one (#273) is only a recording waiting to be transcribed.
  var finished: [Dictation] { items.filter { !$0.isUnfinished } }

  /// Adds a dictation, then deletes the `recording` it was transcribed from. While the iPhone is locked nothing can be
  /// saved: the dictation is listed, and both wait for the unlock (or for the app to find the recording again, if iOS
  /// ends it first).
  func add(_ d: Dictation, recording: String? = nil) throws {
    try loadBeforeSaving()
    items.insert(d, at: 0)
    if let recording { transcribed.append(recording) }
    try save()
  }

  /// The iPhone is unlocked: reads the file if it could not be read before, and saves what could not be saved.
  func unlocked() {  // internal for tests: the notification that calls it is system-wide
    load()
    if loaded, !transcribed.isEmpty { try? save() }
  }

  /// Adds the dictations the keyboard finished by itself (#243) in date order, then removes them from its inbox; only
  /// after History is saved, so a failed save keeps them waiting. Ids History already has are not added twice (a quit
  /// between the save and the removal), except that a finished dictation replaces the unfinished entry it was
  /// transcribed from (#273). A kept recording with no entry anywhere (iOS ended the app or the keyboard while it
  /// recorded, or the keyboard could not write the entry) joins as an unfinished one. Waits while the file cannot be
  /// read yet (locked).
  func takeKeyboardDictations() {
    load()
    guard loaded else { return }
    var waiting = inbox.map { KeyboardDictationInbox.read(from: $0) } ?? []
    let known = underWay.union(items.map(\.id) + waiting.map(\.id))
    waiting += UnfinishedAudio.entries(in: audio).filter { !known.contains($0.id) }
    guard !waiting.isEmpty else { return }
    var merged = items, changed = false
    for d in waiting {
      if let i = merged.firstIndex(where: { $0.id == d.id }) {
        let keep = Dictation.newer(merged[i], d)
        if keep != merged[i] { merged[i] = keep; changed = true }
      } else {
        merged.append(d)
        changed = true
      }
    }
    if changed {
      let before = items
      items = merged.sorted { $0.date > $1.date }
      do { try save() } catch { items = before; return }
    }
    if let inbox { KeyboardDictationInbox.acknowledge(waiting, in: inbox) }
  }

  func delete(_ id: Dictation.ID) throws {
    try loadBeforeSaving()
    let before = items
    let gone = items.filter { $0.id == id }
    items.removeAll { $0.id == id }
    do { try save() } catch { items = before; throw error }
    for d in gone { if let a = d.audio { UnfinishedAudio.remove(a, in: audio) } }
  }

  /// Puts a transcribed dictation in place of its unfinished entry (same id), then deletes the recording.
  func finish(_ d: Dictation) throws {
    try loadBeforeSaving()
    guard let i = items.firstIndex(where: { $0.id == d.id }), let a = items[i].audio else { return }
    let before = items
    items[i] = d
    do { try save() } catch { items = before; throw error }
    UnfinishedAudio.remove(a, in: audio)
  }

  /// A save writes the whole list, so it waits until the list on disk has been read.
  private func loadBeforeSaving() throws {
    load()
    guard loaded else { throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: file.path]) }
  }

  /// Deletes every dictation and the file that held them.
  func clear() throws {
    // the files first: if one cannot be removed, the list stays as it is on disk and Clear can be tried again
    for f in files where FileManager.default.fileExists(atPath: f.path) { try FileManager.default.removeItem(at: f) }
    try KeyboardDictationInbox.clear(inbox)  // the keyboard's dictations not yet added hold text too
    try UnfinishedAudio.clear(audio)  // and the recordings not transcribed yet
    RecentDictations.write([], to: recent)  // and the keyboard's copy
    transcribed = []
    items = []
    objectWillChange.send()  // Storage re-reads bytes and hasFiles
  }

  /// The history file and, if it once failed to decode, the copy kept beside it: both hold dictation text.
  private var files: [URL] { [file, file.appendingPathExtension("unreadable")] }

  /// Those files, the keyboard's dictations waiting to be added, and the recordings not transcribed yet.
  private var filesOnDisk: [URL] { files + [inbox].compactMap { $0 } + recordings }

  private var recordings: [URL] {
    guard let audio else { return [] }
    return (try? FileManager.default.contentsOfDirectory(at: audio, includingPropertiesForKeys: nil)) ?? []
  }

  /// Something to clear: dictations, or an unreadable earlier history still on disk.
  var hasFiles: Bool { !items.isEmpty || filesOnDisk.contains { FileManager.default.fileExists(atPath: $0.path) } }

  /// The bytes the history files take: text, and the recordings of dictations not transcribed yet.
  var bytes: Int64 {
    filesOnDisk.reduce(0) { total, f in
      let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
      return total + Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0)
    }
  }

  private func save() throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder.v2t.encode(items).write(to: file, options: [.atomic, .completeFileProtection])
    transcribed.forEach { UnfinishedAudio.remove($0, in: audio) }
    transcribed = []
    RecentDictations.write(items, to: recent)
  }

  static var defaultFile: URL {
    URL.applicationSupportDirectory.appending(path: "history.json")
  }
}
