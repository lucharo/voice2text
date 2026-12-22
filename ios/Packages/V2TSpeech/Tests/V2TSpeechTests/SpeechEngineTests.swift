import FluidAudio
import Testing
@testable import V2TSpeech

struct SpeechEngineTests {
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

    #expect(repository.filter(SpeechEngine.cohereNanoLoads) == [
      "q8/cohere_encoder_v3.mlmodelc", "q8/cohere_encoder_v3.mlmodelc/weights/weight.bin",
      "q8/cohere_cross_kv.mlmodelc", "q8/cohere_decoder_cache_external_v5_int8.mlmodelc/model.mil", "q8/vocab.json",
    ])
  }
}
