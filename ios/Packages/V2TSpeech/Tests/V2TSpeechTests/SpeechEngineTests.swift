import FluidAudio
import Foundation
import Testing
@testable import V2TSpeech

/// A model that needs loading again for each language, and says which it was loaded for.
private struct PerLanguage: SpeechBackend {
  static let displayName = "Test", downloadMB = 1, memoryMB = 1
  static let pin = (repository: "test/test", revision: "0")
  static let repo = Repo.parakeetV3
  let language: String
  static func isComplete(in folder: URL) -> Bool { true }
  static func load(from folder: URL, modelsDirectory: URL?, language: String, allowDownload: Bool,
                   progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws -> Self { Self(language: language) }
  func isLoaded(for language: String) -> Bool { language == self.language }
  func transcribe(_ samples: [Float], language: String) async throws -> String { "\(samples.count) in \(self.language)" }
}

struct SpeechEngineTests {
  /// The engine runs any model it is given, loading it again for a language it was not loaded for, and never after
  /// its files may be gone.
  @Test func theEngineRunsAnyModelItIsGiven() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "v2t-any-model-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let engine = SpeechEngine(speech: .parakeet, backend: PerLanguage.self, modelsDirectory: folder)
    await #expect(throws: SpeechEngine.EngineError.self) { try await engine.transcribe([0], language: "en") }

    try await engine.prepare(language: "en", allowDownload: false) { _ in }
    let english = try await engine.transcribe([0, 0], language: "en")
    let spanish = try await engine.transcribe([0, 0, 0], language: "es")
    await engine.unload()

    #expect([english, spanish] == ["2 in en", "3 in es"])
    await #expect(throws: SpeechEngine.EngineError.self) { try await engine.transcribe([0], language: "es") }
  }

  @Test func timingDistinguishesTheFirstPredictionAfterEachLanguageLoad() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "speech-timing-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let engine = SpeechEngine(speech: .parakeet, backend: PerLanguage.self, modelsDirectory: folder)
    try await engine.prepare(language: "en", allowDownload: false) { _ in }
    for expected in [true, false] {
      let (events, sink) = AsyncStream<SpeechEngine.DecodeTiming>.makeStream()
      _ = try await engine.transcribe([0], language: "en") { sink.yield($0) }
      sink.finish()
      let rows = await events.reduce(into: [SpeechEngine.DecodeTiming]()) { $0.append($1) }
      #expect(rows.map(\.first) == [expected])
      #expect(rows.allSatisfy { $0.idle >= .zero && $0.elapsed >= .zero })
    }
    #expect(await engine.isLoaded(for: "es") == false)
    try await engine.prepareLanguage("es")
    #expect(await engine.isLoaded(for: "es"))
    let result = try await engine.transcribe([0], language: "es") { #expect($0.first) }
    #expect(result == "1 in es")
  }

  @Test func aCachedModelNeverShowsAsDownloading() {
    // FluidAudio's cached fast path reports a download of zero files at the download weight
    let cached = DownloadProgress(fractionCompleted: 0.5, phase: .downloading(completedFiles: 0, totalFiles: 0))
    #expect(SpeechEngine.state(for: cached) == .loading)
    #expect(SpeechEngine.state(for: .init(fractionCompleted: 0.75, phase: .compiling(modelName: "Encoder"))) == .loading)
  }

  @Test func theBarShowsTheDownloadAlone() {
    #expect(SpeechEngine.state(for: .init(fractionCompleted: 0, phase: .listing)) == .downloading(0))
    #expect(SpeechEngine.state(for: .init(fractionCompleted: 0.25, phase: .downloading(completedFiles: 1, totalFiles: 4))) == .downloading(0.5))
    #expect(SpeechEngine.state(for: .init(fractionCompleted: 0.5, phase: .downloading(completedFiles: 4, totalFiles: 4))) == .downloading(1))
  }

  /// Nano's files are fetched without a compile phase, so the whole fraction is the download.
  @Test func aDownloadByItselfFillsTheBar() {
    let half = DownloadProgress(fractionCompleted: 0.5, phase: .downloading(completedFiles: 2, totalFiles: 4))

    #expect(SpeechEngine.state(for: half, downloadShare: 1) == .downloading(0.5))
  }

  /// Its folder in the repository also holds older exports, word timings and `.mlpackage` sources, 3.4 GB in all.
  @Test func cohereNanoDownloadsOnlyWhatItLoads() {
    let repository = [
      "q8/cohere_encoder.mlmodelc", "q8/cohere_encoder_v3.mlmodelc", "q8/cohere_encoder_v3.mlmodelc/weights/weight.bin",
      "q8/cohere_encoder_v3.mlpackage", "q8/cohere_cross_kv.mlmodelc", "q8/cohere_decoder_cache_external_v5.mlmodelc",
      "q8/cohere_decoder_cache_external_v5_int8.mlmodelc/model.mil", "q8/cohere_alignment_head.mlmodelc",
      "q8/alignment_tokenizer.json", "q8/vocab.json",
    ]

    #expect(repository.filter(CohereNanoBackend.loads) == [
      "q8/cohere_encoder_v3.mlmodelc", "q8/cohere_encoder_v3.mlmodelc/weights/weight.bin",
      "q8/cohere_cross_kv.mlmodelc", "q8/cohere_decoder_cache_external_v5_int8.mlmodelc/model.mil", "q8/vocab.json",
    ])
  }
}
