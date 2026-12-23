import CoreML
import Foundation
import V2TCore
import V2TPieces

public struct EngineError: Error, CustomStringConvertible {
  public let description: String
  public init(_ description: String) { self.description = description }
}

/// Parakeet v3's four Core ML models, run as v2t/coreml.py's `CoreMLParakeet` runs them: the preprocessor on the CPU,
/// the rest on the CPU and Neural Engine, audio up to 5 s and 8 s through the shorter encoder windows when given.
public actor Parakeet: SpeechModel {
  public nonisolated let cutter = PieceCutter.mac
  static let window = 240_000, shortWindows = [("w5", 501), ("w8", 801)]  // coreml_windows.SHORT_WINDOWS

  let preprocessor, encoder, decoder, jointModel: MLModel
  let shortEncoders: [(frames: Int, model: MLModel)]
  let vocab: [Int: String]
  var favoured: FavouredTerms?

  /// `short`: the encoder with the shorter windows that v2t builds in Python (coreml_windows.ensure_short_encoder).
  public init(models: URL, short: URL? = nil) throws {
    func load(_ url: URL, _ units: MLComputeUnits = .cpuAndNeuralEngine, function: String? = nil) throws -> MLModel {
      let configuration = MLModelConfiguration()
      configuration.computeUnits = units
      if let function {
        guard #available(macOS 15, *) else { throw EngineError("the shorter windows need macOS 15") }
        configuration.functionName = function
      }
      return try MLModel(contentsOf: url, configuration: configuration)
    }
    preprocessor = try load(models.appendingPathComponent("Preprocessor.mlmodelc"), .cpuOnly)
    encoder = try load(models.appendingPathComponent("Encoder_v2.mlmodelc"))
    decoder = try load(models.appendingPathComponent("Decoder.mlmodelc"))
    jointModel = try load(models.appendingPathComponent("JointDecisionv3.mlmodelc"))
    shortEncoders = try short.map { url in
      try Self.shortWindows.map { (frames: $0.1, model: try load(url, function: $0.0)) }
    } ?? []
    let words = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: models.appendingPathComponent("parakeet_v3_vocab.json")))
    vocab = Dictionary(uniqueKeysWithValues: words.compactMap { key, word in Int(key).map { ($0, word) } })
  }

  /// The folder with the models: FluidAudio's own when it has them, as in v2t/coreml.py, else Hugging Face's cache, with
  /// 0.63 GB downloaded the first time. `progress` gets the bytes there so far, out of `HubModel.parakeet.bytes`.
  public static func folder(progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> URL {
    let fluidAudio = URL.applicationSupportDirectory.appending(path: "FluidAudio/Models/parakeet-tdt-0.6b-v3")
    return try await HubCache().folder(of: .parakeet, elsewhere: fluidAudio, progress: progress)
  }

  /// Text for 16 kHz mono samples of any length, one window per piece.
  public func transcribe(_ samples: [Float]) throws -> String {
    try cutter.ranges(in: samples)
      .map { piece in try autoreleasepool { try decode(samples[piece]) } }
      .filter { !$0.isEmpty }.joined(separator: " ")
  }

  public func favour(_ terms: [String]) { favoured = FavouredTerms(terms, vocab: vocab) }

  private func decode(_ samples: ArraySlice<Float>) throws -> String {
    let audio = try zeros([1, Self.window])
    samples.withUnsafeBufferPointer { from in
      floats(audio).update(from: from.baseAddress!, count: from.count)
    }
    let mel = try run(preprocessor, ["audio_signal": audio, "audio_length": int(samples.count)])
    let length = try array(mel, "mel_length"), frames = length[0].intValue
    let features = try array(mel, "mel")
    let encoded: MLFeatureProvider
    if let short = shortEncoders.first(where: { frames <= $0.frames }) {
      encoded = try run(short.model, ["mel": pick(features, frames: 0..<short.frames), "mel_length": length])
    } else {
      encoded = try run(encoder, ["mel": features, "mel_length": length])
    }
    let encoderFrames = try array(encoded, "encoder")

    let start = State(predicted: encoderFrames, hidden: try zeros([2, 1, 640]), cell: try zeros([2, 1, 640]))
    let tokens = try tdtGreedy(
      frames: array(encoded, "encoder_length")[0].intValue, start: start, favoured: favoured
    ) { frame, state in
      let scores = try run(
        jointModel, ["encoder_step": pick(encoderFrames, frames: frame..<frame + 1), "decoder_step": state.predicted])
      return SpeechStep(
        try array(scores, "token_id")[0].intValue, try array(scores, "duration")[0].intValue,
        candidates: favoured == nil ? [] : try candidates(scores))
    } predict: { token, state in
      let out = try run(
        decoder,
        ["targets": int(token, shape: [1, 1]), "target_length": int(1), "h_in": state.hidden, "c_in": state.cell])
      return State(predicted: try array(out, "decoder"), hidden: try array(out, "h_out"), cell: try array(out, "c_out"))
    }
    return detokenize(tokens, vocab)
  }

  /// What the prediction network said last, and its own state. `predicted` is read only after the first token.
  private struct State { let predicted, hidden, cell: MLMultiArray }

  private func run(_ model: MLModel, _ inputs: [String: MLMultiArray]) throws -> MLFeatureProvider {
    try model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
  }
}

private func array(_ output: MLFeatureProvider, _ name: String) throws -> MLMultiArray {
  guard let value = output.featureValue(for: name)?.multiArrayValue else { throw EngineError("no \(name) output") }
  return value
}

/// The joint model's likeliest tokens with their logits.
private func candidates(_ scores: MLFeatureProvider) throws -> [(token: Int, logit: Double)] {
  let ids = try array(scores, "top_k_ids"), logits = try array(scores, "top_k_logits")
  return (0..<ids.count).map { (ids[$0].intValue, logits[$0].doubleValue) }
}

private func int(_ value: Int, shape: [NSNumber] = [1]) throws -> MLMultiArray {
  let array = try MLMultiArray(shape: shape, dataType: .int32)
  array[0] = NSNumber(value: value)
  return array
}

private func floats(_ array: MLMultiArray) -> UnsafeMutablePointer<Float> {
  array.dataPointer.assumingMemoryBound(to: Float.self)
}

private func zeros(_ shape: [Int]) throws -> MLMultiArray {
  let array = try MLMultiArray(shape: shape as [NSNumber], dataType: .float32)
  floats(array).update(repeating: 0, count: array.count)
  return array
}

/// The given frames (last axis) of a [1, channels, frames] array, packed: Core ML may pad its own outputs' rows.
func pick(_ source: MLMultiArray, frames: Range<Int>) throws -> MLMultiArray {
  guard source.dataType == .float32, source.shape.count == 3, frames.upperBound <= source.shape[2].intValue else {
    throw EngineError("cannot take frames \(frames) of a \(source.shape) array")
  }
  let channels = source.shape[1].intValue, row = source.strides[1].intValue, step = source.strides[2].intValue
  let packed = try MLMultiArray(shape: [1, source.shape[1], NSNumber(value: frames.count)], dataType: .float32)
  let from = floats(source), to = floats(packed)
  for channel in 0..<channels {
    for (at, frame) in frames.enumerated() { to[channel * frames.count + at] = from[channel * row + frame * step] }
  }
  return packed
}
