import Engine
import Foundation
import V2TCleanup
import V2TMac

/// The speech-only tool's flags, plus `--cleanup MODEL_FOLDER`, `--mode strict|casual` (casual) and `--vocabulary
/// FILE`, the dictionary's terms one per line.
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
  let cleanup = try await Cleanup(
    model: URL(fileURLWithPath: options["--cleanup"]!), mode: mode, vocabulary: terms.split(separator: "\n").map(String.init))
  try await runEngine(rest, clean: cleanup.clean)
} catch {
  FileHandle.standardError.write(Data("v2t-engine-cleanup: \(error)\n".utf8))
  exit(1)
}
