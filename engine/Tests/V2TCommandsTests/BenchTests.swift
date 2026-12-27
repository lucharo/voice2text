import ArgumentParser
import Foundation
import Testing
import V2TCore
import V2TStore

private extension Desk {
  func install(_ name: String) {
    shelf.files[name] = ModelFiles(areThere: true, folder: self["models"], bytes: 10)
  }

  /// Stand in for the second copy of the program, not the one that picks the models and writes the tables.
  func putWorker() throws {
    try putTool("Applications/Voice2Text.app/Contents/Resources/v2t", """
      [ "$1 $2 $4" = 'bench --worker --repeat' ] || exit 9
      printf '%s\\n' "$5 $6 $7 $8" >> '\(self["calls"].path)'
      echo private-output; echo private-error >&2
      [ "$8" != --download ] || exit 0
      case "$7" in
        *parakeet*) echo '{"load":1,"peak":2,"seconds":[[3,1,2],[2,1,3],[4,1,2]],"audio":[4,8,12]}' > "$3" ;;
        *nano*) echo '{"load":2,"seconds":[[2,4],[1,5],[8,2]],"audio":[6,12,20]}' > "$3" ;;
        *ASR*) exit 7 ;;
        *) echo '{"load":0.5,"seconds":[[2,1,3],[2,4,3],[1,2,3]]}' > "$3" ;;
      esac
      """)
  }
}

@Test func benchRunsBothTablesFromInstalledModelsAndSavesWhatItPrints() async throws {
  let desk = try Desk()
  try desk.putWorker()
  desk.install(OfferedSpeech.parakeet.name)
  desk.install(OfferedCleanup.qwenSmall.name)
  desk.shelf.needs[OfferedSpeech.bark.name] = "needs macOS 15"

  let said = try await desk.finish(["bench"])

  #expect(said.status == 0)
  #expect(desk.text("calls") == "3 --stt-models FluidInference/parakeet-tdt-0.6b-v3-coreml \n3 --cleanup-models mlx-community/Qwen3.5-0.8B-4bit \n3 --cleanup-models apple-intelligence \n")
  #expect(said.err.contains("Skipped Cohere Nano: not downloaded"))
  #expect(said.err.contains("needs macOS 15") && said.err.contains("Skipped Ollama"))
  #expect(said.out.contains("v2t 1.2.3") && said.out.contains("macOS may have the files cached"))
  #expect(said.out.contains("| Speech | Parakeet v3 (default) |"))
  #expect(said.out.contains("| Peak memory | 2.00 GB |"))
  #expect(said.out.contains("| Short | 2.000 s (2.0×) |"))
  #expect(said.out.contains("| Cleanup | Qwen3.5 0.8B | Apple Intelligence (on this Mac) |"))
  #expect(said.out.contains("| Load | 0.500 s | 0.500 s |"))
  #expect(!said.out.contains("private-") && !said.err.contains("private-"))
  let files = try FileManager.default.contentsOfDirectory(atPath: desk[".v2t/benchmarks/results"].path)
  #expect(files.count == 1)
  let file = try #require(files.first)
  #expect(file.hasSuffix(".md") && desk.text(".v2t/benchmarks/results/\(file)") == said.out)
}

@Test func benchDownloadsOnlyNamedModelsAndContinuesAfterAWorkerDies() async throws {
  let desk = try Desk()
  try desk.putWorker()
  desk.install(OfferedSpeech.qwen.name)

  let said = try await desk.finish([
    "bench", "--stt", "--stt-models", "qwen3-asr", "cohere-nano", "--repeat", "2", "--out", "{home}/run.md",
  ])

  #expect(said.status == 0 && desk.text("run.md") == said.out)
  #expect(desk.text("calls") == "2 --stt-models mlx-community/Qwen3-ASR-1.7B-8bit \n2 --stt-models FluidInference/cohere-transcribe-2.0-nano-coreml --download\n2 --stt-models FluidInference/cohere-transcribe-2.0-nano-coreml \n")
  #expect(said.err.contains("Qwen3-ASR 1.7B") && said.err.contains("7"))
  #expect(said.out.contains("| Speech | Cohere Nano |") && said.out.contains("| Long | 5.000 s (4.0×) |"))
  #expect(!FileManager.default.fileExists(atPath: desk[".v2t/benchmarks"].path))
}

@Test func benchAcceptsOldCleanupSpecsAndShowsNoOllamaClientMemory() async throws {
  let desk = try Desk(["ollama/manifests/registry.ollama.ai/library/qwen3/4b-instruct-2507-q4_K_M": "{}"])
  try desk.putWorker()
  desk.install(OfferedCleanup.qwenSmall.name)

  let said = try await desk.finish([
    "bench", "--cleanup", "--cleanup-models", "mlx:mlx-community/Qwen3.5-0.8B-4bit", "ollama:qwen3:4b-instruct-2507-q4_K_M",
  ])

  #expect(said.status == 0 && !said.out.contains("| Speech |"))
  #expect(said.out.contains("| Cleanup | Qwen3.5 0.8B | Ollama · qwen3:4b |"))
  #expect(said.out.contains("| Peak memory | - | - |"))
  #expect(said.out.contains("| Sample 2 | 3.000 s | 3.000 s |"))
}

@Test func benchFailsIfNothingCouldRun() async throws {
  let desk = try Desk()
  try desk.putWorker()
  desk.install(OfferedSpeech.qwen.name)

  let said = try await desk.finish(["bench", "--stt"])

  #expect(said.status == 1 && said.out.isEmpty && said.err.contains("No models ran"))
}

@Test(arguments: [["--repeat", "0"], ["--stt-models", "whisper"], ["--cleanup-models", "mlx:missing"]])
func benchRejectsInvalidRequestsBeforeStartingAnyWorker(_ options: [String]) async throws {
  let desk = try Desk()
  try desk.putWorker()

  await #expect(throws: ValidationError.self) { try await desk.finish(["bench"] + options) }
  #expect(desk.text("calls") == nil)
}

@Test func benchWorkerUsesGeneratedSpeechNotTheDictionaryOrHistory() async throws {
  let desk = try Desk([".v2t/dictionary.txt": "private-word\n"])
  desk.install(OfferedSpeech.parakeet.name)
  try desk.write(wav([Int16](repeating: 900, count: 16_000)), to: "sound.wav")
  try desk.putTool("mac/say", "printf '%s\\n' \"$5\" >> '\(desk["texts"].path)'; /usr/bin/touch \"$4\"")
  try desk.putTool("mac/afconvert", "/bin/cp '\(desk["sound.wav"].path)' \"$8\"")

  let said = try await desk.finish([
    "bench", "--worker", "{home}/row", "--repeat", "2", "--stt-models", "parakeet-coreml:FluidInference/parakeet-tdt-0.6b-v3-coreml",
  ])

  #expect(said.status == 0 && said.out.isEmpty)
  let texts = try #require(desk.text("texts"))
  #expect(texts.split(separator: "\n").map { $0.prefix(3) } == ["Hey", "So ", "Rig"])
  #expect(await desk.shelf.ear.loads == 1)
  #expect(await desk.shelf.ear.heard.count == 10)  // silence, then a warm-up and two runs apiece
  #expect(await desk.shelf.ear.favoured.allSatisfy(\.isEmpty))
  #expect(!FileManager.default.fileExists(atPath: desk.store.history.path))
  let row = try #require(desk.text("row"))
  #expect(row.contains("audio") && !row.contains("hello there"))
}

@Test func benchWorkerTimesCleanupWithoutSpeech() async throws {
  let desk = try Desk([".v2t/dictionary.txt": "private-word\n"])
  desk.install(OfferedCleanup.v2tSmall.name)

  let said = try await desk.finish(["bench", "--worker", "{home}/row", "--repeat", "1", "--cleanup-models", "v2t-cleanup-0.8B"])

  #expect(said.status == 0 && said.out.isEmpty)
  #expect(await desk.shelf.ear.loads == 0)
  #expect(await desk.shelf.broom.loads == 1)
  #expect(await desk.shelf.broom.modes.count == 4)  // first reply to warm it, then three samples
  #expect(await desk.shelf.broom.vocabulary.isEmpty)
  #expect(!FileManager.default.fileExists(atPath: desk.store.history.path))
  let row = try #require(desk.text("row"))
  #expect(row.contains("seconds") && !row.contains("standup"))
}

@Test func benchWorkerSaysWhyAModelFailed() async throws {
  let desk = try Desk()
  await desk.shelf.broom.fail(["no such tokenizer"])

  let said = try await desk.finish(["bench", "--worker", "{home}/row", "--cleanup-models", "apple"])

  #expect(said.status == 1 && said.err == "no such tokenizer\n" && said.out.isEmpty)
  #expect(desk.text("row") == nil)
}

@Test func benchWorkerRefusesToDownloadIfFilesDisappear() async throws {
  let desk = try Desk()

  let said = try await desk.finish(["bench", "--worker", "{home}/row", "--cleanup-models", "Qwen3.5-2B"])

  #expect(said.status != 0 && desk.text("row") == nil)
  #expect(await desk.shelf.broom.loads == 0)
}
