import Foundation

/// A dictation's recording saved to `UnfinishedAudio` while it is being made, so iOS ending the app or the keyboard
/// mid-sentence loses its last few seconds at most, not all of it. The file appears with the first save, so a stray tap
/// writes none, and it goes once the text is in History. Until then its name is enough for History to find it.
@MainActor final class SavedRecording {
  /// Also the id of its History entry, so the finished text replaces the unfinished one.
  let id = UUID()
  let language: String
  private let directory: URL?
  private var savedAt = ContinuousClock.now
  private var file: FileHandle?
  /// Samples in the file.
  private var count = 0

  var name: String { UnfinishedAudio.name(id: id, language: language) }

  init(language: String, in directory: URL?) {
    self.language = language
    self.directory = directory
  }

  /// Saves what `source` has recorded since the last time, every three seconds however often it is called.
  func save(from source: AudioSource) {
    guard ContinuousClock.now - savedAt >= .seconds(3) else { return }
    savedAt = .now
    append(source.captured(from: count))
  }

  /// The recording has ended with these samples: saves the rest. False when the file does not hold all of them.
  @discardableResult
  func finish(_ samples: [Float]) -> Bool {
    append(Array(samples.dropFirst(count)))
    try? file?.close()
    file = nil
    // an earlier save failed (the disk was full): write it whole
    return count == samples.count || UnfinishedAudio.write(samples, id: id, language: language, in: directory) != nil
  }

  func remove() {
    try? file?.close()
    file = nil
    UnfinishedAudio.remove(name, in: directory)
  }

  private func append(_ samples: [Float]) {
    guard !samples.isEmpty else { return }
    do {
      if count == 0 { file = try UnfinishedAudio.create(name, in: directory) }
      guard let file else { return }
      try file.write(contentsOf: UnfinishedAudio.pcm(samples))
      count += samples.count
    } catch {
      dictationLog.error("recording not saved: \(error.localizedDescription, privacy: .public)")
      try? file?.close()
      file = nil
    }
  }
}
