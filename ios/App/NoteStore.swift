import Foundation
import Observation

struct VoiceNote: Codable, Identifiable, Equatable {
  let id: UUID
  let date: Date
  var text: String
  /// Where the note stands with the address it goes to (NoteWebhook); nil for one that stays on this device.
  var sending: Sending?
  /// How long the recording was and what it sounded like; nil for a note from before v2t kept them. The recording itself
  /// is deleted once it is text.
  var sound: NoteSound?

  enum Sending: String, Codable { case waiting, sent }
}

/// A recording's length in seconds and its loudness from start to end, in `NoteSound.bars` steps of 0...100.
struct NoteSound: Codable, Equatable {
  static let bars = 48
  let length: TimeInterval
  let levels: [UInt8]

  init(samples: [Float]) {
    length = Double(samples.count) / Double(UnfinishedAudio.rate)
    let width = max(1, Int((Double(samples.count) / Double(Self.bars)).rounded(.up)))
    levels = stride(from: 0, to: samples.count, by: width).map { start in
      let part = samples[start..<min(start + width, samples.count)]
      let rms = (part.reduce(Float(0)) { $0 + $1 * $1 } / Float(part.count)).squareRoot()
      return UInt8((DictationChannel.meterLevel(rms: rms) * 100).rounded())
    }
  }

  /// The loudness in `count` steps of 0...1, each the average of its stretch. The loudest is 1, unless all of it was
  /// quiet, so a soft voice shows its shape and a silent room stays flat.
  static func condensed(_ levels: [Float], to count: Int) -> [Float] {
    guard !levels.isEmpty else { return Array(repeating: 0, count: count) }
    let means = (0..<count).map { step in
      let start = step * levels.count / count
      let part = levels[start..<max(start + 1, (step + 1) * levels.count / count)]
      return part.reduce(0, +) / Float(part.count)
    }
    let loudest = max(means.max() ?? 0, 0.2)
    return means.map { $0 / loudest }
  }

  /// "0:42", and "1:02:05" from an hour on.
  static func clock(_ length: TimeInterval) -> String {
    Duration.seconds(length.rounded(.down)).formatted(.time(pattern: length < 3600 ? .minuteSecond : .hourMinuteSecond))
  }

  /// "42 seconds", for VoiceOver.
  static func spoken(_ length: TimeInterval) -> String {
    Duration.seconds(length.rounded(.down)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
  }
}

/// Notes stay in the app container. The Action button can save while the phone is locked after its first unlock.
@MainActor @Observable final class NoteStore {
  private let directory: URL
  private var file: URL { directory.appending(path: "notes.json") }
  private var pendingDirectory: URL { directory.appending(path: "Unfinished") }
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

  /// Does nothing for a note deleted meanwhile.
  func setSending(_ sending: VoiceNote.Sending?, for id: VoiceNote.ID) throws {
    try loadIfNeeded()
    guard let index = notes.firstIndex(where: { $0.id == id }), notes[index].sending != sending else { return }
    var updated = notes
    updated[index].sending = sending
    try write(updated)
  }

  func delete(_ id: VoiceNote.ID) throws {
    try loadIfNeeded()
    try write(notes.filter { $0.id != id })
  }

  /// A stopped recording is kept here until its text is saved. This directory isn't shared with History or the keyboard.
  func keepRecording(_ samples: [Float], id: UUID, date: Date, language: String) throws {
    try prepareDirectory()
    try preparePendingDirectory()
    guard let name = UnfinishedAudio.write(samples, id: id, language: language, in: pendingDirectory) else {
      throw CocoaError(.fileWriteUnknown)
    }
    try FileManager.default.setAttributes([.creationDate: date], ofItemAtPath: pendingDirectory.appending(path: name).path)
  }

  func pendingRecording() -> Dictation? {
    UnfinishedAudio.entries(in: pendingDirectory).first { entry in !notes.contains { $0.id == entry.id } }
  }

  func readRecording(_ name: String) -> [Float]? { UnfinishedAudio.read(name, in: pendingDirectory) }

  func removeRecording(_ id: UUID) {
    for recording in UnfinishedAudio.entries(in: pendingDirectory) where recording.id == id {
      if let name = recording.audio { UnfinishedAudio.remove(name, in: pendingDirectory) }
    }
  }

  #if targetEnvironment(simulator)
  func replaceFile(with data: Data) {
    try? prepareDirectory()
    try? data.write(to: file)
  }
  #endif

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

  private func prepareDirectory() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  /// Temporary recordings waiting to be transcribed are excluded from device backups; saved notes stay eligible.
  private func preparePendingDirectory() throws {
    try FileManager.default.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
    var folder = pendingDirectory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try folder.setResourceValues(values)
  }

  private func write(_ updated: [VoiceNote]) throws {
    try prepareDirectory()
    try JSONEncoder().encode(updated).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    notes = updated
  }
}
