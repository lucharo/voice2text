import Foundation
import V2TKeyboardCore
import V2TSpeech

/// The speech model as DictationService uses it: `SpeechEngine` (V2TSpeech) in the app, a stub in unit tests (as
/// `AudioSource` stands in for the microphone).
protocol SpeechModel: Sendable {
  func prepare(language: String, allowDownload: Bool, progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws
  func unload() async
  func isLoaded(for language: String) async -> Bool
  func prepareLanguage(_ language: String) async throws
  func transcribe(_ samples: [Float], language: String, report: @Sendable (SpeechEngine.DecodeTiming) -> Void) async throws -> String
  func transcribe(_ samples: [Float], language: String) async throws -> String
}

extension SpeechEngine: SpeechModel {}

extension SpeechModel {
  // Test models accept any language unless they opt in to reloading.
  func isLoaded(for language: String) async -> Bool { true }
  func prepareLanguage(_ language: String) async throws {}
  func transcribe(_ samples: [Float], language: String, report: @Sendable (SpeechEngine.DecodeTiming) -> Void) async throws -> String {
    try await transcribe(samples, language: language)
  }
}

/// One numeric correlation key for the load wait and each prediction, including pieces decoded before Done.
/// Hold the log generation from the mic tap so clearing the log mid-recording discards its late events too.
struct SpeechTrace: Sendable {
  private let log: KeyboardDebugLog
  private let generation: Int
  private let id = ProcessInfo.processInfo.systemUptime
  private let keyboard: Bool

  init?(_ log: KeyboardDebugLog?, keyboard: Bool) {
    guard let log else { return nil }
    self.log = log
    generation = log.generation.current
    self.keyboard = keyboard
  }

  private func record(_ fields: [LogField]) {
    log.log("speech-timing", [.init("run_s", .d(id)), .init("keyboard", .i(keyboard ? 1 : 0))] + fields, generation: generation)
    log.flush()
  }

  func waited(_ elapsed: Duration) { record([.init("load_wait_ms", .d(elapsed.seconds * 1000))]) }

  func decoded(_ timing: SpeechEngine.DecodeTiming) {
    record([.init("first", .i(timing.first ? 1 : 0)), .init("idle_s", .d(timing.idle.seconds)),
            .init("decode_ms", .d(timing.elapsed.seconds * 1000))])
  }
}
