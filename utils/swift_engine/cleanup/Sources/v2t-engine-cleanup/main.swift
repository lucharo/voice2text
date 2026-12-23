import Engine
import Foundation
import V2TCleanup
import V2TCore
import V2TMLXCleanup
import V2TMac

/// The speech-only tool's flags, plus `--cleanup MODEL_FOLDER` (or `default`, downloaded the first time), `--mode
/// strict|casual` (casual) and `--vocabulary FILE`, the dictionary's terms one per line.
do {
  var options = ["--cleanup": "", "--mode": "casual", "--vocabulary": ""], rest: [String] = []
  var arguments = CommandLine.arguments.dropFirst()
  while let argument = arguments.popFirst() {
    if options[argument] != nil { options[argument] = arguments.popFirst() ?? "" } else { rest.append(argument) }
  }
  guard let mode = CleanupMode(rawValue: options["--mode"]!), !options["--cleanup"]!.isEmpty else {
    throw EngineError("usage: --cleanup FOLDER [--mode strict|casual] [--vocabulary FILE], and the speech-only tool's flags")
  }
  let terms = options["--vocabulary"]!.isEmpty ? "" : try String(contentsOfFile: options["--vocabulary"]!, encoding: .utf8)
  let vocabulary = terms.split(separator: "\n").map(String.init)
  let model = options["--cleanup"]!
  let cleanup = try await MLXCleanup(
    model: model == "default" ? HubCache().download(.qwen35) : URL(fileURLWithPath: model))
  try await cleanup.prepare(mode: mode, vocabulary: vocabulary)
  try await runEngine(rest) { text in
    let (clean, report) = await cleanup.clean(text, mode: mode, vocabulary: vocabulary)
    guard report.failed == 0 else { throw EngineError("the model failed on \(report.failed) of \(report.chunks) chunks") }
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
