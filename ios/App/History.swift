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

  /// The keyboard's dictations waiting to join History (#243); nil for a History of its own (UI tests' seeded one),
  /// which never takes the real ones.
  let inbox: URL?
  private var keptObserver: DarwinObserver?

  init(file: URL = History.defaultFile, inbox: URL? = nil) {
    self.file = file
    self.inbox = inbox
    load()
    if inbox != nil {
      // a dictation the keyboard finishes while v2t is in front (its Try it field) joins at once
      keptObserver = DictationChannel.observe(KeyboardDictationInbox.kept) { [weak self] in self?.takeKeyboardDictations() }
    }
    unlockObserver = NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.load() }
    }
  }

  /// Reads the file, unless it was read already.
  func load() {
    guard !loaded else { return }
    guard FileManager.default.fileExists(atPath: file.path) else { loaded = true; return }
    guard let data = try? Data(contentsOf: file) else { return }  // locked: tried again on unlock and before a save
    loaded = true
    do {
      items = try JSONDecoder.v2t.decode([Dictation].self, from: data)
    } catch {
      try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable"))
    }
  }

  func add(_ d: Dictation) throws {
    try loadBeforeSaving()
    items.insert(d, at: 0)
    try save()
  }

  /// Adds the dictations the keyboard finished by itself (#243) in date order, then removes them from its inbox; only
  /// after History is saved, so a failed save keeps them waiting. Ids History already has are not added twice (a quit
  /// between the save and the removal). Waits while the file cannot be read yet (locked).
  func takeKeyboardDictations() {
    guard let inbox else { return }
    load()
    guard loaded else { return }
    let waiting = KeyboardDictationInbox.read(from: inbox)
    guard !waiting.isEmpty else { return }
    let have = Set(items.map(\.id))
    let new = waiting.filter { !have.contains($0.id) }
    if !new.isEmpty {
      let before = items
      items = (items + new).sorted { $0.date > $1.date }
      do { try save() } catch { items = before; return }
    }
    KeyboardDictationInbox.remove(Set(waiting.map(\.id)), from: inbox)
  }

  func delete(_ id: Dictation.ID) throws {
    try loadBeforeSaving()
    items.removeAll { $0.id == id }
    try save()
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
    items = []
    objectWillChange.send()  // Storage re-reads bytes and hasFiles
  }

  /// The history file and, if it once failed to decode, the copy kept beside it: both hold dictation text.
  private var files: [URL] { [file, file.appendingPathExtension("unreadable")] }

  /// Those files and the keyboard's dictations waiting to be added: all of it is dictation text.
  private var filesOnDisk: [URL] { files + [inbox].compactMap { $0 } }

  /// Something to clear: dictations, or an unreadable earlier history still on disk.
  var hasFiles: Bool { !items.isEmpty || filesOnDisk.contains { FileManager.default.fileExists(atPath: $0.path) } }

  /// The bytes the history files take; dictations are kept as text only, never audio.
  var bytes: Int64 {
    filesOnDisk.reduce(0) { total, f in
      let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
      return total + Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0)
    }
  }

  private func save() throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder.v2t.encode(items).write(to: file, options: [.atomic, .completeFileProtection])
  }

  static var defaultFile: URL {
    URL.applicationSupportDirectory.appending(path: "history.json")
  }
}
