import FluidAudio
import Foundation

struct NemotronBackend: SpeechBackend {
  static let displayName = "NVIDIA Nemotron-Labs Unified ASR 0.6B (int8)"
  static let downloadMB = 627  // int8 encoder, decoder, joint, vocab at the pinned revision
  static let memoryMB = 32  // inside a keyboard on an iPhone 16 Pro: the Neural Engine keeps the weights outside it
  static let pin = (repository: "FluidInference/nemotron-labs-unified-asr-0.6b-coreml", revision: "bd13ddde81d3134719c520845346b3252daf3175")
  static var repo: Repo { UnifiedConfig(family: .nemotronMultilingual(.en)).family.repo }

  let manager: UnifiedAsrManager
  /// The language prompt is fixed per manager.
  let language: NemotronUnifiedLanguage

  static func isComplete(in folder: URL) -> Bool {
    let family = UnifiedConfig(family: .nemotronMultilingual(.en)).family
    let names = [family.offlineEncoderFile(precision: .int8), family.decoderFile, family.jointDecisionFile, family.vocab]
    return ModelStore.hasAll(names, in: folder)
  }

  static func load(from folder: URL, modelsDirectory: URL?, language: String, allowDownload: Bool,
                   progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws -> Self {
    let language = Self.language(language)
    let manager = UnifiedAsrManager(config: UnifiedConfig(family: .nemotronMultilingual(language)), encoderPrecision: .int8)
    // it takes the folder that holds the model's folder
    try await manager.loadModels(to: modelsDirectory, configuration: nil, progressHandler: { progress(SpeechEngine.state(for: $0)) })
    return Self(manager: manager, language: language)
  }

  func isLoaded(for language: String) -> Bool { Self.language(language) == self.language }

  func transcribe(_ samples: [Float], language: String) async throws -> String { try await manager.transcribe(samples) }

  /// "auto" lets Nemotron pick, which measured slightly worse on Spanish (FLEURS 3.60% vs 3.38% told, #85).
  static func language(_ code: String) -> NemotronUnifiedLanguage { NemotronUnifiedLanguage(rawValue: code) ?? .en }
}
