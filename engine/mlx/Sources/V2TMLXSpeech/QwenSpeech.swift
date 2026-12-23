import Foundation
import MLX
import MLXAudioSTT
import V2TCore
import V2TPieces

/// Qwen3-ASR 1.7B on MLX (`QwenASRSTT` in v2t/backends.py): more accurate than Parakeet and several times slower. It hears
/// the language of each piece itself.
public actor QwenSpeech: SpeechModel {
  /// Python's cuts for it: pieces of about 30 s.
  public nonisolated let cutter = PieceCutter(pieceSeconds: 30, searchSeconds: 5)
  private let model: Qwen3ASRModel

  /// `folder` holds `HubModel.qwenASR`. The first load writes the `tokenizer.json` that model comes without into it.
  public init(model folder: URL) async throws { model = try await Qwen3ASRModel.fromModelDirectory(folder) }

  public func transcribe(_ samples: [Float]) -> String {
    cutter.ranges(in: samples)
      .map { model.generate(audio: MLXArray(padded(samples[$0]))).text }
      .filter { !$0.isEmpty }.joined(separator: " ")
  }

  /// Favours nothing, as in Python; the dictionary's replacements still apply to its text.
  public func favour(_ terms: [String]) {}
}
