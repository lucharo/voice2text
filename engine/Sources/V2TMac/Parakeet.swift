@preconcurrency import CoreML
import Foundation
import V2TCore
import V2TPieces

public struct EngineError: Error, CustomStringConvertible {
  public let description: String
  public init(_ description: String) { self.description = description }
}

/// Parakeet v3's four Core ML models, run as v2t/coreml.py's `CoreMLParakeet` runs them: the preprocessor on the CPU,
/// the rest on the CPU and Neural Engine, audio up to 5 s and 8 s through the shorter encoder windows once added. Bark
/// 3.0 Pro, a fine-tune of it for English, runs the same way: `init(bark:)`.
public actor Parakeet: SpeechModel {
  public nonisolated let cutter: PieceCutter
  static let window = 240_000

  let preprocessor, encoder, decoder, jointModel: MLModel
  /// The shorter windows in use, shortest first: the order they are added in.
  private var shortEncoders: [(window: ShortWindow, model: MLModel)] = []
  private let models: URL, isBark: Bool
  let vocab: [Int: String]
  /// Samples of silence put before each piece.
  let lead: Int
  var favoured: FavouredTerms?
  private var terms: [String] = []
  private var pinned: [PinnedFiles]
  private var lastUsed: ContinuousClock.Instant

  /// Ready for a recording of any length with the 15 s window alone; `addShortWindows` brings the shorter ones.
  public init(models: URL) throws { try self.init(models: models, isBark: false, cutter: .mac, lead: 0) }

  /// Bark 3.0 Pro, from `barkFolder`. A quarter of a second of silence goes before each piece, as in its makers' tests, so
  /// its pieces are that much shorter than Parakeet's.
  @available(macOS 15, *)
  public init(bark: URL) throws { try self.init(models: bark, isBark: true, cutter: Self.barkCutter, lead: Self.barkLead) }

  static let barkCutter = PieceCutter(searchSeconds: 2.75), barkLead = 4_000

  private init(models: URL, isBark: Bool, cutter: PieceCutter, lead: Int) throws {
    (self.models, self.isBark) = (models, isBark)
    self.cutter = cutter
    self.lead = lead
    let others = PinnedFiles.mappedByCoreML()
    preprocessor = try load(models.appendingPathComponent("Preprocessor.mlmodelc"), .cpuOnly)
    encoder = try load(models.appendingPathComponent("Encoder_v2.mlmodelc"))
    decoder = try load(models.appendingPathComponent("Decoder.mlmodelc"))
    jointModel = try load(models.appendingPathComponent("JointDecisionv3.mlmodelc"))
    let words = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: models.appendingPathComponent("parakeet_v3_vocab.json")))
    vocab = Dictionary(uniqueKeysWithValues: words.compactMap { key, word in Int(key).map { ($0, word) } })
    pinned = [PinnedFiles(PinnedFiles.mappedByCoreML().subtracting(others).sorted())]
    lastUsed = .now
  }

  /// Brings the shorter windows into use one by one, which make a short dictation quicker and change no words. macOS takes
  /// up to a minute to prepare each for the Neural Engine the first time; dictations go on meanwhile, in the 15 s window.
  /// Parakeet's come from the encoder Python's engine made under `root`, v2t's own folder for models, else made there now.
  /// There are none before macOS 15, or for another version of the model. An error leaves out those not in use yet, and so
  /// does a `parakeet` that is nil by then: it is asked for only when needed, so a caller can let go of it meanwhile.
  public static func addShortWindows(to parakeet: @Sendable () -> Parakeet?, under root: URL) async throws {
    guard #available(macOS 15, *), let (models, isBark) = parakeet().map({ ($0.models, $0.isBark) }) else { return }
    let own = models.appending(path: "Encoder_v2.mlmodelc")
    guard let short = isBark ? own : try await ShortWindows.encoder(for: models, under: root) else { return }
    let windows = isBark ? ShortWindow.bark : ShortWindow.parakeet
    for window in windows {
      guard let isThere = await parakeet()?.uses(window) else { return }
      if isThere { continue }
      try ShortWindows.checkRoom(spare: ShortWindows.spareDisk)
      let others = PinnedFiles.mappedByCoreML()
      let configuration = MLModelConfiguration()
      configuration.computeUnits = .cpuAndNeuralEngine
      configuration.functionName = window.name
      let model = try await MLModel.load(contentsOf: short, configuration: configuration)
      await parakeet()?.use(window, model, PinnedFiles(PinnedFiles.mappedByCoreML().subtracting(others).sorted()))
    }
  }

  /// How many shorter windows it has so far.
  public var shortWindows: Int { shortEncoders.count }

  private func uses(_ window: ShortWindow) -> Bool { shortEncoders.contains { $0.window.name == window.name } }

  private func use(_ window: ShortWindow, _ model: sending MLModel, _ files: PinnedFiles) {
    guard !uses(window) else { return }
    shortEncoders.append((window, model))
    pinned.append(files)
  }

  /// The folder with the models: FluidAudio's own when it has them, as in v2t/coreml.py, else Hugging Face's cache, with
  /// 0.63 GB downloaded the first time. `progress` gets the bytes there so far, out of `HubModel.parakeet.bytes`.
  public static func folder(progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> URL {
    try await HubCache().folder(of: .parakeet, elsewhere: fluidAudio, progress: progress)
  }
  /// Whether they are there.
  public static var files: ModelFiles { HubCache().files(of: .parakeet, elsewhere: fluidAudio) }
  private static var fluidAudio: URL { .applicationSupportDirectory.appending(path: "FluidAudio/Models/parakeet-tdt-0.6b-v3") }

  /// The folder with Bark 3.0 Pro's models: the one Python's engine built under `root`, v2t's own folder for models, else
  /// Hugging Face's cache, with 0.64 GB downloaded the first time.
  public static func barkFolder(under root: URL, progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> URL {
    try await HubCache().folder(of: .bark, elsewhere: builtBark(under: root), progress: progress)
  }
  /// Whether they are there.
  public static func barkFiles(under root: URL) -> ModelFiles { HubCache().files(of: .bark, elsewhere: builtBark(under: root)) }
  private static func builtBark(under root: URL) -> URL { root.appending(path: "underdog-bark-3.0-pro-coreml") }

  /// Text for 16 kHz mono samples of any length, one window per piece.
  public func transcribe(_ samples: [Float]) throws -> String {
    try cutter.ranges(in: samples)
      .map { piece in try autoreleasepool { try decode(samples[piece]) } }
      .filter { !$0.isEmpty }.joined(separator: " ")
  }

  /// Wakes the Neural Engine with a second of silence when the model has not run for a minute, and gives the time that
  /// took. Called as a recording starts, so the wait is over before the words are needed.
  @discardableResult public func warmIfIdle(_ idle: Duration = .seconds(60)) throws -> Duration? {
    guard lastUsed.duration(to: .now) >= idle else { return nil }
    return try ContinuousClock().measure { _ = try decode([Float](repeating: 0, count: 16_000)[...]) }
  }

  /// Called before every dictation; only other terms than the last take any time. Bark favours nothing: its joint model
  /// names only its best token.
  public func favour(_ terms: [String]) {
    guard namesCandidates, terms != self.terms else { return }
    (self.terms, favoured) = (terms, FavouredTerms(terms, vocab: vocab))
  }
  private var namesCandidates: Bool { jointModel.modelDescription.outputDescriptionsByName["top_k_ids"] != nil }

  private func decode(_ samples: ArraySlice<Float>) throws -> String {
    defer { lastUsed = .now }
    let mel = try run(preprocessor, Self.sound(samples, after: lead))
    let length = try array(mel, "mel_length"), frames = length[0].intValue
    let features = try array(mel, "mel")
    let encoded: MLFeatureProvider
    if let short = shortEncoders.first(where: { frames <= $0.window.covers }) {
      encoded = try run(short.model, ["mel": pick(features, frames: 0..<short.window.takes), "mel_length": length])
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

  /// What the preprocessor hears: `lead` samples of silence, the piece, and silence up to the whole window.
  static func sound(_ piece: ArraySlice<Float>, after lead: Int) throws -> [String: MLMultiArray] {
    guard lead + piece.count <= window else { throw EngineError("a piece of \(piece.count) samples does not fit the window") }
    let audio = try zeros([1, window])
    piece.withUnsafeBufferPointer { from in
      if let start = from.baseAddress { (floats(audio) + lead).update(from: start, count: from.count) }
    }
    return ["audio_signal": audio, "audio_length": try int(lead + piece.count)]
  }

  /// What the prediction network said last, and its own state. `predicted` is read only after the first token.
  private struct State { let predicted, hidden, cell: MLMultiArray }

  private func run(_ model: MLModel, _ inputs: [String: MLMultiArray]) throws -> MLFeatureProvider {
    try model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
  }
}

private func load(_ url: URL, _ units: MLComputeUnits = .cpuAndNeuralEngine) throws -> MLModel {
  let configuration = MLModelConfiguration()
  configuration.computeUnits = units
  return try MLModel(contentsOf: url, configuration: configuration)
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
