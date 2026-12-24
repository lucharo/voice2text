import Foundation

/// A dictation's recording saved to `UnfinishedAudio` while it is being made, so iOS ending the app or the keyboard
/// mid-sentence loses its last few seconds at most, not all of it. The file appears with the first save, so a stray tap
/// writes none, and it goes once the text is in History. Until then its name is enough for History to find it.
@MainActor final class SavedRecording {
  /// Also the id of its History entry, so the finished text replaces the unfinished one.
  let id = UUID()
  let language: String
  private let directory: URL?
  private let interval: Duration
  private var savedAt = ContinuousClock.now
  /// Samples known to be in the file.
  private var count = 0

  var name: String { UnfinishedAudio.name(id: id, language: language) }
  /// Something of it is on disk, though perhaps not all of it (the disk was full).
  var isOnDisk: Bool { count > 0 }

  init(language: String, in directory: URL?, every interval: Duration = .seconds(3)) {
    self.language = language
    self.directory = directory
    self.interval = interval
  }

  /// Saves what `source` has recorded since the last time, every few seconds however often it is called. What could
  /// not be saved is tried again with the next.
  func save(from source: AudioSource) {
    guard ContinuousClock.now - savedAt >= interval else { return }
    savedAt = .now
    append(source.captured(from: count))
  }

  /// The recording has ended with these samples: saves the rest.
  func finish(_ samples: [Float]) {
    append(Array(samples.dropFirst(count)))
    if count < samples.count, UnfinishedAudio.write(samples, id: id, language: language, in: directory) != nil { count = samples.count }
  }

  func remove() { UnfinishedAudio.remove(name, in: directory) }

  private func append(_ samples: [Float]) {
    guard !samples.isEmpty else { return }
    do {
      try UnfinishedAudio.append(samples, to: name, after: count, in: directory)
      count += samples.count
    } catch {
      dictationLog.error("recording not saved: \(error.localizedDescription, privacy: .public)")
    }
  }
}
