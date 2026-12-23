import Engine
import Foundation
import V2TCleanup
import V2TCore
import V2TMLXCleanup
import V2TMLXSpeech
import V2TMac

/// The speech-only tool's flags, plus `--qwen MODEL_FOLDER` to transcribe with Qwen3-ASR (or `default`, downloaded the first
/// time), `--cleanup` with a model `cleaner` knows, `--mode strict|casual` (casual) and `--vocabulary FILE`, the dictionary's
/// terms one per line.
do {
  var options = ["--qwen": "", "--cleanup": "", "--mode": "casual", "--vocabulary": ""], rest: [String] = []
  var arguments = CommandLine.arguments.dropFirst()
  while let argument = arguments.popFirst() {
    if options[argument] != nil { options[argument] = arguments.popFirst() ?? "" } else { rest.append(argument) }
  }
  guard let mode = CleanupMode(rawValue: options["--mode"]!), !(options["--cleanup"]! + options["--qwen"]!).isEmpty else {
    throw EngineError("usage: [--qwen FOLDER] [--cleanup default|2b|4b|apple|ollama[:MODEL]|FOLDER] [--mode strict|casual] [--vocabulary FILE], and the speech-only tool's flags")
  }
  let terms = options["--vocabulary"]!.isEmpty ? "" : try String(contentsOfFile: options["--vocabulary"]!, encoding: .utf8)
  let vocabulary = terms.split(separator: "\n").map(String.init)
  var speech: (() async throws -> any SpeechModel)?
  if case let path = options["--qwen"]!, !path.isEmpty {
    speech = { try await QwenSpeech(model: path == "default" ? HubCache().download(.qwenASR) : URL(fileURLWithPath: path)) }
  }
  guard !options["--cleanup"]!.isEmpty else {
    try await runEngine(rest, speech: speech)
    exit(0)
  }
  let cleanup = try await cleaner(options["--cleanup"]!)
  if let cleanup = cleanup as? MLXCleanup { try await cleanup.prepare(mode: mode, vocabulary: vocabulary) }
  try await runEngine(rest, speech: speech) { text in
    let (clean, report) = await cleanup.clean(text, mode: mode, vocabulary: vocabulary)
    guard report.failed == 0 else { throw EngineError("\(report.failed) of \(report.chunks) chunks failed: \(report.failure ?? "")") }
    let words = report.words
    return [
      "clean": clean,
      "stats": [
        "chunks": report.chunks, "limited": report.limited, "guarded": report.guarded,
        "restored": words.restored, "reverted": words.reverted, "removed": words.removed,
      ],
    ]
  }
} catch {
  FileHandle.standardError.write(Data("v2t-engine-cleanup: \(error)\n".utf8))
  exit(1)
}

/// Qwen3.5 0.8B for `default`, `2b` and `4b`, each downloaded the first time, or from a folder; `apple`, Apple's own; or a
/// model of a running Ollama.
func cleaner(_ name: String) async throws -> any CleanupModel {
  switch name {
  case "default": return try await MLXCleanup(model: HubCache().download(.qwen35))
  case "2b": return try await MLXCleanup(model: HubCache().download(.qwen35_2B))
  case "4b": return try await MLXCleanup(model: HubCache().download(.qwen35_4B))
  case "apple":
    guard #available(macOS 26, *) else { throw EngineError("Apple Intelligence needs macOS 26") }
    return try AppleCleanup()
  case "ollama": return OllamaCleanup()
  case let name where name.hasPrefix("ollama:"): return OllamaCleanup(model: String(name.dropFirst("ollama:".count)))
  default: return try await MLXCleanup(model: URL(fileURLWithPath: name))
  }
}
