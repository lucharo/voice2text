import Foundation
import V2TCore
import V2TDictation
import V2TStore

/// Writes whole recordings with the models the settings name, one after the other in the order they come.
actor Transcriber {
  struct Written: Sendable {
    /// As heard, and as it is given out.
    var raw = "", text = "", replaced = 0
    /// How long each step took.
    var speechSeconds = 0.0, cleanupSeconds = 0.0
  }

  nonisolated let settings: Settings, speech: ModelChoice<any SpeechModel>, cleanup: ModelChoice<any CleanupModel>
  private let folder: StoreFolder, warn: @Sendable (String) -> Void
  private var model: (any SpeechModel)?, cleaner: (any CleanupModel)?, last: Task<Void, Never>?

  init(_ settings: Settings, _ models: any Models, in folder: StoreFolder, warn: @escaping @Sendable (String) -> Void) {
    (self.settings, self.folder, self.warn) = (settings, folder, warn)
    (speech, cleanup) = (models.speech(for: settings), models.cleanup(for: settings))
  }

  var isReady: Bool { model != nil }

  func load() async throws { try await inTurn { _ = try await $0.loaded() } }

  /// The speech model. A second of silence shows whether it runs, and spares the first recording the wait that takes.
  private func loaded() async throws -> any SpeechModel {
    if let model { return model }
    let model = try await speech.load()
    _ = try await model.transcribe([Float](repeating: 0, count: 16_000))
    self.model = model
    return model
  }

  func write(_ samples: [Float], cleans: Bool) async throws -> Written {
    try await inTurn { own in
      let model = try await own.loaded()
      let dictionary = try UserDictionary.read(in: own.folder)  // each time: a change applies at once
      await model.favour(own.settings.favourDictionary ? dictionary.favoured : [])
      var written = Written(), began = Self.now
      if !samples.isEmpty { written.raw = try await model.transcribe(samples).trimmingCharacters(in: .whitespacesAndNewlines) }
      written.speechSeconds = Self.now - began
      written.text = written.raw
      if cleans, !written.raw.isEmpty {
        began = Self.now
        written.text = await own.clean(written.raw, dictionary.terms)
        written.cleanupSeconds = Self.now - began
      }
      let (text, fired) = dictionary.apply(to: written.text)
      (written.text, written.replaced) = (text, fired.count)
      return written
    }
  }

  /// What was heard is better than nothing, so a model that fails leaves that. One that did not load is tried again next time.
  private func clean(_ raw: String, _ vocabulary: [String]) async -> String {
    do {
      let cleaner: any CleanupModel
      if let loaded = self.cleaner { cleaner = loaded } else { cleaner = try await cleanup.load() }
      self.cleaner = cleaner
      let (text, report) = await cleaner.clean(raw, mode: settings.cleanupMode, vocabulary: vocabulary)
      if let failure = report.failure { warn("cleanup failed (\(failure)): \(report.failed) of \(report.chunks) parts stay as heard") }
      return text
    } catch {
      warn("cleanup failed (\(error)), kept the raw text")
      return raw
    }
  }

  private func inTurn<Value: Sendable>(_ work: @escaping @Sendable (isolated Transcriber) async throws -> Value) async throws -> Value {
    let before = last
    let task = Task {
      await before?.value
      return try await work(self)
    }
    last = Task { _ = await task.result }
    return try await task.value
  }

  private static var now: Double { ProcessInfo.processInfo.systemUptime }
}
