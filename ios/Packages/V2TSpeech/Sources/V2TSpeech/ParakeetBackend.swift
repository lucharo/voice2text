import FluidAudio
import Foundation

struct ParakeetBackend: SpeechBackend {
  static let displayName = "NVIDIA Parakeet TDT 0.6B v3"
  static let downloadMB = 630  // the Mac app's listed size for the same Core ML files (v2t/backends.py)
  static let memoryMB = 630  // the bench app on an iPhone 16 Pro went from 54 to 682 MB: far more than a keyboard gets
  static let pin = (repository: "FluidInference/parakeet-tdt-0.6b-v3-coreml", revision: "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe")
  static let repo = Repo.parakeetV3

  let manager: AsrManager

  static func isComplete(in folder: URL) -> Bool {
    // modelsExist only checks that the paths exist; also reject half-downloaded bundles
    AsrModels.modelsExist(at: folder, version: .v3, encoderPrecision: .int8V2) && ModelStore.allBundlesLoadReady(in: folder)
  }

  static func load(from folder: URL, modelsDirectory: URL?, language: String, allowDownload: Bool,
                   progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws -> Self {
    let models = try await AsrModels.downloadAndLoad(
      to: modelsDirectory == nil ? nil : folder, version: .v3, encoderPrecision: .int8V2,
      progressHandler: { progress(SpeechEngine.state(for: $0)) })
    let manager = AsrManager(config: .default)
    try await manager.loadModels(models)
    return Self(manager: manager)
  }

  func transcribe(_ samples: [Float], language: String) async throws -> String {
    var state = TdtDecoderState.make()
    return try await manager.transcribe(samples, decoderState: &state).text
  }
}
