// Cohere Transcribe 2 Nano (450M, 14 languages) through FluidAudio's CoherePipeline on Core ML (#275): the
// same call as the Mac grid's `fluidaudio` runtime (utils/asr_grid/fa_helper), so phone and Mac rows compare.
import CoreML
import FluidAudio
import Foundation

/// Options: `lang` clip (default: es for the FLEURS clips, whose ids start fleurs-es/, en for the rest) or a
/// language code; `units` for the encoder and decoder (ane, the default, gpu, cpu or all).
///
/// The model folder holds one precision folder of FluidInference/cohere-transcribe-2.0-nano-coreml (q8: the
/// INT8 encoder, or f16), flattened: cohere_encoder_v3.mlmodelc, cohere_decoder_cache_external_v4.mlmodelc
/// and vocab.json. Verbatim transcripts, no word timestamps. `s` is the whole transcribeLong call with the
/// audio in memory (mel, one encoder pass per 35 s window, the greedy decode).
final class CohereNano: Arm, @unchecked Sendable {
  let set = ItemSet.speech
  let dir: URL, lang: String, units: MLComputeUnits
  let pipeline = CoherePipeline()
  var models: CoherePipeline.LoadedModels?

  init(dir: URL, options: [String: String]) {
    self.dir = dir
    lang = options["lang"] ?? "clip"
    units = computeUnits(options["units"])
  }

  func language(for item: Item) throws -> CohereAsrConfig.Language {
    if lang == "clip" { return item.id.hasPrefix("fleurs-es/") ? .spanish : .english }
    guard let l = CohereAsrConfig.Language(rawValue: lang) else { throw BenchError("cohere-nano: unknown lang \(lang)") }
    return l
  }

  func load() async throws -> [String: Any] {
    models = try await CoherePipeline.loadModels(
      encoderDir: dir, decoderDir: dir, vocabDir: dir, model: .transcribe2Nano,
      computeUnits: units, wordTimestamps: false)
    let first = try ItemSet.speech.load()[0]
    _ = try await run(try loadWav(first.file), try language(for: first))
    return [:]
  }

  func run(_ samples: [Float], _ l: CohereAsrConfig.Language) async throws -> [String: Any] {
    guard let m = models else { throw BenchError("cohere-nano: not loaded") }
    let t = ContinuousClock.now
    let text = try await pipeline.transcribeLong(audio: samples, models: m, language: l, transcriptMode: .verbatim).text
    return ["text": text, "s": (ContinuousClock.now - t).seconds]
  }

  func process(_ item: Item) async throws -> [String: Any] {
    try await run(try loadWav(item.file), try language(for: item)).merging(["dur": item.dur]) { a, _ in a }
  }

  func unload() { models = nil }
}
