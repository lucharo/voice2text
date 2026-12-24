import Foundation
import Testing

@testable import V2TCommands
@testable import V2TStore

@Test func writesAFileAndRemembersIt() async throws {
  let desk = try Desk([".v2t/dictionary.txt": "Anthropic\nthere => dear Lucía\n"])
  try desk.write(spoken, to: "talk/one.wav")
  let clipboard = Clipboard()
  desk.copy = clipboard.take
  let said = try await desk.finish(["transcribe", "{home}/talk/one.wav"])
  #expect(said.out == "hello dear Lucía\n" && said.status == 0)
  #expect(said.err.hasPrefix("v2t transcribe · parakeet-v3-coreml · 1 file\n") && said.err.hasSuffix("✓ copied to clipboard (3 words)\n"))
  #expect(clipboard.texts == ["hello dear Lucía"])
  #expect(await desk.shelf.ear.favoured == [["Anthropic", "dear Lucía"]])
  #expect(await desk.shelf.broom.loads == 0)

  var row = try #require(try History(in: desk.store, version: "").records().first)
  for changing in ["id", "ts", "host", "stt_s"] { #expect(row.removeValue(forKey: changing) != nil) }
  #expect(row == [
    "version": "1.2.3", "trigger": "file", "source": .text(desk["talk/one.wav"].path), "audio_s": .real(0.05), "backend": "parakeet-coreml",
    "model": "FluidInference/parakeet-tdt-0.6b-v3-coreml", "mode": "casual", "cleanup_s": .real(0), "replacements": .int(1),
    "raw": "hello there", "clean": "hello dear Lucía", "outcome": "printed",
  ])
}

@Test func takesPathsFromTheHomeFolderInQuotes() async throws {
  let desk = try Desk(["other.toml": "[transcription]\nbackend = \"cohere-nano\"\n"])
  try desk.write(spoken, to: "a.wav")
  let up = NSHomeDirectory().split(separator: "/").map { _ in "/.." }.joined()
  let said = try await desk.finish(["transcribe", "--config", "~\(up){home}/other.toml", "~\(up){home}/a.wav"])
  #expect(said.out == "hello there\n" && said.err.hasPrefix("v2t transcribe · cohere-nano · "))
}

@Test func writesTheOtherFilesWhenOneCannotBeRead() async throws {
  let desk = try Desk(["b.m4a": "not a recording"])
  for name in ["a.wav", "c.wav"] { try desk.write(spoken, to: name) }
  let files = ["{home}/a.wav", "{home}/b.m4a", "{home}/c.wav"]
  let bare = try await desk.finish(["transcribe"] + files)
  #expect(bare.out == "# a.wav\nhello there\n\n# c.wav\nhello there\n" && bare.status == 1)
  #expect(bare.err.contains("\n  b.m4a: ffmpeg is not installed (brew install ffmpeg)\n"))
  try desk.putFfmpeg("exit 1")
  let deaf = try await desk.finish(["transcribe"] + files)
  #expect(deaf.err.contains("\n  b.m4a: could not decode the audio in b.m4a\n") && deaf.status == 1)
  #expect(try History(in: desk.store, version: "").records().count == 4)
}

@Test(arguments: [("--clean", "strict"), ("--strict", "strict"), ("--casual", "casual")])
func cleansWhenAsked(flag: String, mode: String) async throws {
  let desk = try Desk([".v2t/config.toml": "[cleanup]\nmode = \"strict\"\n", ".v2t/dictionary.txt": "Kat\n"])
  try desk.write(spoken, to: "a.wav")
  let said = try await desk.finish(["transcribe", flag, "{home}/a.wav"])
  #expect(said.out == "Hello there.\n")
  #expect(await desk.shelf.broom.modes.map(\.rawValue) == [mode])
  #expect(await desk.shelf.broom.vocabulary == ["Kat"])
  let row = try #require(try History(in: desk.store, version: "").records().first)
  let kept = ["mode", "raw", "clean", "cleanup_engine", "cleanup_model"].map { row[$0] }
  #expect(kept == [.text(mode), "hello there", "Hello there.", "mlx", "mlx-community/Qwen3.5-0.8B-4bit"])
}

@Test func keepsWhatWasHeardWhenTheCleanupModelFails() async throws {
  let desk = try Desk()
  try desk.write(spoken, to: "a.wav")
  await desk.shelf.broom.fail(["no memory"])
  let said = try await desk.finish(["transcribe", "--clean", "{home}/a.wav"])
  #expect(said.out == "hello there\n" && said.status == 0)
  #expect(said.err.contains("  cleanup failed (no memory), kept the raw text\n"))
}

@Test func takesAnotherModelAndOtherSettings() async throws {
  let desk = try Desk(["other.toml": "[transcription]\nbackend = \"whisper\"\n[behavior]\nsave_history = false\n"])
  try desk.write(spoken, to: "a.wav")
  for name in ["cohere-nano", "FluidInference/cohere-transcribe-2.0-nano-coreml"] {
    let said = try await desk.finish(["transcribe", "--model", name, "{home}/a.wav"])
    #expect(said.err.hasPrefix("v2t transcribe · cohere-nano · "))
  }
  #expect(try History(in: desk.store, version: "").records().map { $0["backend"] } == ["cohere-nano", "cohere-nano"])
  let gone = try await desk.finish(["transcribe", "--config", "{home}/other.toml", "{home}/a.wav"])
  #expect(gone.err.hasPrefix("v2t no longer has Whisper, so it uses Parakeet v3.\nv2t transcribe · parakeet-v3-coreml · "))
  #expect(try History(in: desk.store, version: "").records().count == 2, "the other settings keep no history")
}

@Test func readsNothingWhenAFileOrModelIsMissing() async throws {
  let desk = try Desk()
  try desk.write(spoken, to: "a.wav")
  let missing = try await desk.finish(["transcribe", "{home}/a.wav", "{home}/b.wav", "{home}"])
  #expect(missing.err == "v2t transcribe: no such file: {home}/b.wav, {home}\n" && missing.status == 1)
  for wrong in [["--model", "whisper"], ["--config", "{home}/none.toml"]] {
    await #expect(throws: (any Error).self) { try await desk.finish(["transcribe", "{home}/a.wav"] + wrong) }
  }
  #expect(await desk.shelf.ear.loads == 0)

  await desk.shelf.ear.change { $0.problem = "weights are missing" }
  let broken = try await desk.finish(["transcribe", "{home}/a.wav"])
  #expect(broken.err.hasSuffix("v2t transcribe: the model did not load: weights are missing\n") && broken.status == 1 && broken.out == "")
}

@Test func readsWavFilesItself() {
  let mixed: [Float] = [2000.0 / 32768, -1000.0 / 32768]
  #expect(AudioFile.wav(wav([1000, 3000, -2000, 0], channels: 2)) == mixed)
  // a part of an odd length is followed by a byte of nothing, and a file still being written says it is longer
  let note = Data("LIST".utf8) + Data([3, 0, 0, 0, 1, 2, 3, 0])
  #expect(AudioFile.wav(wav([16384], before: note, size: .max)) == [0.5])
  #expect(AudioFile.wav(wav([])) == [])
  #expect(AudioFile.wav(wav([1], rate: 44_100)) == nil)
  #expect(AudioFile.wav(Data("RIFF....WAVEfmt ".utf8)) == nil)
}

private final class Clipboard: @unchecked Sendable {
  private(set) var texts: [String] = []
  var take: @Sendable (String) -> Bool {
    { text in
      self.texts.append(text)
      return true
    }
  }
}
