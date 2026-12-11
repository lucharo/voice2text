import Foundation
import Observation

struct VoiceNote: Codable, Identifiable, Equatable {
  let id: UUID
  let date: Date
  var text: String
}

/// Notes stay in the app container. The Action button can save while the phone is locked after its first unlock.
@MainActor @Observable final class NoteStore {
  private let directory: URL
  private var file: URL { directory.appending(path: "notes.json") }
  private(set) var notes: [VoiceNote] = []
  private(set) var readError: String?
  private var loaded = false

  init(directory: URL = URL.applicationSupportDirectory.appending(path: "Voice Notes")) {
    self.directory = directory
  }

  func load() {
    do { try loadIfNeeded() } catch { readError = "Couldn't open your notes." }
  }

  func save(_ note: VoiceNote) throws {
    try loadIfNeeded()
    var updated = notes.filter { $0.id != note.id }
    updated.append(note)
    try write(updated.sorted { $0.date > $1.date })
  }

  func delete(_ id: VoiceNote.ID) throws {
    try loadIfNeeded()
    try write(notes.filter { $0.id != id })
  }

  private func loadIfNeeded() throws {
    guard !loaded else { return }
    do {
      notes = try JSONDecoder().decode([VoiceNote].self, from: Data(contentsOf: file))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      // A new install has no file. Any other read or decode failure must keep the existing notes intact.
      notes = []
    }
    loaded = true
    readError = nil
  }

  private func write(_ updated: [VoiceNote]) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var folder = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try folder.setResourceValues(values)
    try JSONEncoder().encode(updated).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    notes = updated
  }
}
