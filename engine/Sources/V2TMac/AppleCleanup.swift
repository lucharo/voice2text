#if canImport(FoundationModels)
  import FoundationModels
  import V2TCleanup
  import V2TCore

  /// Cleanup by Apple's own model, asked as the iPhone app asks it (ios/Shared/Cleaner.swift) and as `AppleCleanup` in
  /// v2t/backends.py does through its helper.
  @available(macOS 26, *)
  public struct AppleCleanup: CleanupModel {
    private let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)

    /// Fails with Apple's reason where the model cannot run: this Mac is too old for it, or Apple Intelligence is off.
    public init() throws {
      if case .unavailable(let reason) = model.availability { throw EngineError("Apple Intelligence: \(reason)") }
    }

    public func reply(to chunk: String, mode: CleanupMode, vocabulary: [String]) async throws -> CleanupReply {
      let instructions = CleanupPrompt.messages(for: chunk, mode: mode, vocabulary: vocabulary)[0].content
      let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: max(64, 3 * outputWords(chunk)))
      return try await withThrowingTaskGroup(of: CleanupReply.self) { group in
        group.addTask {
          let session = LanguageModelSession(model: model, instructions: instructions)
          return try await CleanupReply(session.respond(to: CleanupPrompt.appleFrame(chunk), options: options).content)
        }
        group.addTask {
          try await Task.sleep(for: .seconds(30))
          throw EngineError("Apple Intelligence did not answer in 30 s")
        }
        defer { group.cancelAll() }
        return try await group.next()!
      }
    }
  }
#endif
