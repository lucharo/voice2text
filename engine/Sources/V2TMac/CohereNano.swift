import V2TCore
import V2TPieces
import V2TSpeech

/// Cohere Transcribe 2 Nano, run by the iPhone app's speech package, so the two apps write the same words.
public struct CohereNano: SpeechModel {
  /// The iPhone app's cuts: on the maintainer's dictations Nano gets fewer words wrong in these pieces than when it hears
  /// the whole recording (internal/faq-evidence.md).
  public let cutter = PieceCutter()
  private let engine = SpeechEngine(speech: .cohereNano)
  private let language: String

  /// Loads the model, with 0.45 GB downloaded the first time into FluidAudio's own folder. `language` is a code such as
  /// "es"; "auto" lets the model hear it. `progress` gets the share downloaded so far, 0 to 1.
  public init(language: String = "auto", progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
    self.language = language
    try await engine.prepare(language: language, allowDownload: true) {
      if case .downloading(let share) = $0 { progress(share) }
    }
  }

  /// Nano takes no words to prefer; the dictionary's replacements still apply to its text.
  public func favour(_ terms: [String]) {}

  public func transcribe(_ samples: [Float]) async throws -> String {
    var texts: [String] = []
    for range in cutter.ranges(in: samples) {
      let text = try await engine.transcribe(Self.padded(samples[range]), language: language)
      if !text.isEmpty { texts.append(text) }
    }
    return texts.joined(separator: " ")
  }

  /// A piece with silence after it up to half a second, as on the iPhone: FluidAudio refuses one too short to hear.
  static func padded(_ piece: ArraySlice<Float>) -> [Float] {
    piece + [Float](repeating: 0, count: max(0, 8_000 - piece.count))
  }
}
