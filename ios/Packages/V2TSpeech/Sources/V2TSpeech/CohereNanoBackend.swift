import FluidAudio
import Foundation

/// Cohere Transcribe 2 Nano.
struct CohereNanoBackend: SpeechBackend {
  static let displayName = "Cohere Transcribe 2 Nano (int8)"
  static let downloadMB = 454  // `files` at the pinned revision's q8
  static let memoryMB = 49  // the most of five loads in the bench app on an iPhone 16 Pro (12 to 49)
  static let pin = (repository: "FluidInference/cohere-transcribe-2.0-nano-coreml", revision: "e7abe35295a4d6e7cea3d8c81655f7223f10b31f")
  static let repo = Repo.cohereTranscribe2NanoCoreml

  let models: CoherePipeline.LoadedModels

  /// The files `CoherePipeline.loadModels` picks for Nano without word timings: the encoder whose squares are safe on
  /// every Neural Engine (FluidAudio #1242), and the int8 decoder with the per-window half of its work split off (#1237).
  static let files = [
    ModelNames.CohereTranscribe.encoderV3CompiledFile, ModelNames.CohereTranscribe.crossKVCompiledFile,
    ModelNames.CohereTranscribe.decoderCacheExternalV5Int8CompiledFile, ModelNames.CohereTranscribe.vocab,
  ]

  /// Whether a path in Nano's repository ("q8/vocab.json", "q8/<model>/weights/weight.bin") belongs to those files.
  static func loads(_ path: String) -> Bool {
    let parts = path.split(separator: "/")
    return parts.count > 1 && files.contains(String(parts[1]))
  }

  static func isComplete(in folder: URL) -> Bool { ModelStore.hasAll(files, in: folder) }

  static func load(from folder: URL, modelsDirectory: URL?, language: String, allowDownload: Bool,
                   progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws -> Self {
    if allowDownload, !isComplete(in: folder) {
      // file by file rather than FluidAudio's own set, which adds 55 MB of word timings; the repository's paths
      // start with the precision's folder, the last part of `folder`
      try await ModelHub.download(
        repo, subdirectory: folder.lastPathComponent, to: folder.deletingLastPathComponent(),
        progressHandler: { progress(SpeechEngine.state(for: $0, downloadShare: 1)) }, shouldSkip: { !loads($0) })
    }
    progress(.loading)
    return Self(models: try await CoherePipeline.loadModels(
      encoderDir: folder, decoderDir: folder, vocabDir: folder, model: .transcribe2Nano, wordTimestamps: false))
  }

  func transcribe(_ samples: [Float], language: String) async throws -> String {
    let language = CohereAsrConfig.Language(rawValue: language)  // nil ("auto"): the model detects it
    // verbatim, as the other models write: its clean mode, which leaves out fillers and repeats, did worse on the
    // maintainer's own dictations (internal/faq-evidence.md)
    return try await CoherePipeline().transcribeLong(
      audio: samples, models: models, language: language, transcriptMode: .verbatim, skipSilentWindows: true).text
  }
}
