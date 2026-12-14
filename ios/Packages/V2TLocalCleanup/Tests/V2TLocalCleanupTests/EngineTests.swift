import Foundation
import Testing
@testable import V2TLocalCleanup

/// The engine on the real model, on this Mac's Neural Engine. Skipped unless V2T_LOCAL_CLEANUP_MODEL names the
/// converted model's folder (628 MB, not in the repository). With V2T_LOCAL_CLEANUP_REFERENCE naming the phone
/// run's rows (`<job>.coreml.jsonl` from utils/phone_bench, #343), it also cleans the first
/// V2T_LOCAL_CLEANUP_LIMIT (default 40) of that run's chunks and compares each with what the phone's bench arm wrote.
/// A model folder that will not load (here, an empty one).
struct EngineLoadFailureTests {
  @Test func aModelThatWillNotLoadIsNotTriedForEveryChunk() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "v2t-no-model-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let engine = LocalCleanupEngine(folder: folder)

    await #expect(throws: LocalCleanupEngine.Failure.loadFailed) { try await engine.clean("um ship it", mode: .casual) }
    #expect(engine.loadHasFailed)
    await #expect(throws: LocalCleanupEngine.Failure.loadFailed) { try await engine.clean("um ship it", mode: .casual) }
    // an explicit load tries again
    await #expect(throws: (any Error).self) { try await engine.load() }
    #expect(engine.loadHasFailed)
  }
}

struct EngineTests {
  static let env = ProcessInfo.processInfo.environment
  static let folder = env["V2T_LOCAL_CLEANUP_MODEL"].map { URL(fileURLWithPath: $0) }

  /// The bench's warm-up dictation took a 500-token prompt on the phone (its load row's `prompt_tokens`), the
  /// casual rules and three examples being 483 of them: the same chat template and tokenizer here give the same
  /// count, and the model answers.
  @Test(.enabled(if: folder != nil))
  func casualPromptTakesTheTokensThePhoneMeasured() async throws {
    let engine = LocalCleanupEngine(folder: try #require(Self.folder))
    let r = try await engine.clean(LocalCleanupEngine.warmText, mode: .casual)
    #expect(r.promptTokens == 500)
    #expect(!r.capped)
    #expect(!r.text.isEmpty)
    #expect(!r.text.contains("<|im_end|>"))
  }

  /// The cache holds the rules and examples after the first chunk, so the next prefills only its own tokens.
  @Test(.enabled(if: folder != nil))
  func laterChunksPrefillOnlyTheirOwnTokens() async throws {
    let engine = LocalCleanupEngine(folder: try #require(Self.folder))
    let r = try await engine.clean("so the meeting is um moved to Thursday at three", mode: .casual)
    #expect(r.prefilled < 30)
    #expect(r.promptTokens > 483)
  }

  @Test(.enabled(if: folder != nil))
  func aCancelledChunkStopsAndTheNextStillCleans() async throws {
    let engine = LocalCleanupEngine(folder: try #require(Self.folder))
    try await engine.load()
    let long = Array(repeating: "and then we talked about the release plan for next week", count: 5).joined(separator: " ")
    let task = Task { try await engine.clean(long, mode: .casual) }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    let r = try await engine.clean("um ship it", mode: .casual)
    #expect(!r.text.isEmpty)
  }

  /// Unloading while a load is under way (Apple's model picked, the model deleted) leaves nothing loaded.
  @Test(.enabled(if: folder != nil))
  func anUnloadDuringALoadKeepsNothingLoaded() async throws {
    let engine = LocalCleanupEngine(folder: try #require(Self.folder))
    let load = Task { try await engine.load() }
    try await Task.sleep(for: .milliseconds(20))  // reading the 7 MB tokenizer alone takes longer
    engine.unload()
    await #expect(throws: CancellationError.self) { try await load.value }
    #expect(!(await engine.isLoaded()))
    #expect(try await engine.load())  // a later load still works
  }

  @Test(.enabled(if: folder != nil && env["V2T_LOCAL_CLEANUP_REFERENCE"] != nil))
  func cleansAsThePhoneBenchDid() async throws {
    let rows = try String(contentsOfFile: Self.env["V2T_LOCAL_CLEANUP_REFERENCE"]!, encoding: .utf8)
      .split(separator: "\n").compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
      .filter { $0["event"] as? String == "clean" }
    var pairs: [(String, String)] = []
    for r in rows {
      guard let ins = r["chunk_in"] as? [String], let outs = r["chunk_out"] as? [String],
            let limited = r["chunk_limited"] as? [Bool] else { continue }
      for (i, pair) in zip(ins, outs).enumerated() where !limited[i] { pairs.append(pair) }
    }
    let limit = Int(Self.env["V2T_LOCAL_CLEANUP_LIMIT"] ?? "40") ?? 40
    let engine = LocalCleanupEngine(folder: try #require(Self.folder))
    var same = 0, seconds: [Double] = []
    for (chunk, phone) in pairs.prefix(limit) {
      let t0 = ContinuousClock.now
      let r = try await engine.clean(chunk, mode: .casual)
      seconds.append((ContinuousClock.now - t0).seconds)
      if r.text == phone { same += 1 } else { print("differs:\n  in:    \(chunk)\n  phone: \(phone)\n  mac:   \(r.text)") }
    }
    let n = min(limit, pairs.count)
    print("same text as the phone on \(same)/\(n) chunks; seconds per chunk p50 \(seconds.sorted()[seconds.count / 2])")
    // Greedy decoding of the same model and prompt: differences come only from the Neural Engine's arithmetic
    // on this Mac against the iPhone's, which can flip a near-tie token
    #expect(Double(same) >= 0.8 * Double(n))
  }
}
