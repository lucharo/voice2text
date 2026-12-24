import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import V2TCleanup
import os

private let log = Logger(subsystem: "es.luischav.v2t", category: "cleanup")

/// Runs the downloaded cleanup model on one chunk (#343). The app sets it once the model is on the device
/// (V2TLocalCleanup, which the keyboard never links); in the keyboard it stays nil, so a Cleaner there can only use
/// Apple's model.
enum LocalCleanupHook {
  /// The cleaned chunk, and whether the model was still writing at its token cap (the chunk is then kept as heard).
  typealias Run = @Sendable (_ chunk: String, _ mode: CleanupMode) async throws -> (text: String, capped: Bool)
  private static let lock = OSAllocatedUnfairLock<Run?>(initialState: nil)
  static var run: Run? {
    get { lock.withLock { $0 } }
    set { lock.withLock { $0 = newValue } }
  }
  /// The chunk size the model was measured with on the phone: its 768-token context holds the prompt, about 60
  /// words and their answer.
  static let chunkWords = 60
}

/// One request to Apple's model: a session with its instructions. Tests stand in for it.
protocol AppleSession: Sendable {
  /// Loads the model, reading the instructions and `prefix` ahead of the request.
  func prewarm(_ prefix: String)
  func respond(to prompt: String, maximumTokens: Int) async throws -> String
}

/// Makes a session with these instructions, or nil when Apple Intelligence cannot run now.
typealias AppleSessionMaker = @Sendable (_ instructions: String) -> (any AppleSession)?

#if canImport(FoundationModels)
private struct DeviceSession: AppleSession {
  let session: LanguageModelSession
  func prewarm(_ prefix: String) { session.prewarm(promptPrefix: Prompt(prefix)) }
  func respond(to prompt: String, maximumTokens: Int) async throws -> String {
    try await session.respond(to: prompt, options: GenerationOptions(sampling: .greedy, maximumResponseTokens: maximumTokens)).content
  }
}
#endif

/// The session made ready for a dictation's first request. It is used once, and only by a request with the same
/// instructions: the dictionary may have changed since.
private final class ReadySession: Sendable {
  private let held = OSAllocatedUnfairLock<(instructions: String, session: any AppleSession)?>(initialState: nil)
  func hold(_ session: any AppleSession, instructions: String) { held.withLock { $0 = (instructions, session) } }
  func take(_ instructions: String) -> (any AppleSession)? {
    held.withLock { h in
      defer { h = nil }
      return h?.instructions == instructions ? h?.session : nil
    }
  }
}

/// Tidies a transcript on the device with Apple Intelligence, set up as measured on an iPhone 16 Pro (#67):
/// the Mac app's casual prompt with the dictionary as instructions, each chunk labelled as dictation in a
/// quoted block (CleanupPrompt.appleFrame, #126) under the permissive content guardrails (0 refusals in
/// 600), greedy, at most 3x the chunk's words, 30 s per chunk. Or, when the user downloaded and picked it, with
/// Qwen2.5 0.5B on the Neural Engine (#343, `LocalCleanupHook`): 60-word chunks, the casual rules and three
/// examples without the dictionary, greedy, at most 3x the chunk's words, 30 s per chunk. Every chunk then passes the Mac's guards: a length guard, and keep_spoken_words,
/// which puts back any word the model dropped or changed that it had no licence to (fillers, repeats,
/// numbers in digits and dictionary spellings excepted; since #253 also restarts, filler phrases, spoken
/// symbols joined and slang units, as on the Mac, where it was measured with Qwen3.5 2B, not yet with
/// Apple's model). Any failure keeps the words as heard, and so does a chunk the model was still writing at its cap.
struct Cleaner: Sendable {
  let kind: Recommendation.Cleanup
  private let makeSession: AppleSessionMaker
  private let ready = ReadySession()

  init(kind: Recommendation.Cleanup, session: @escaping AppleSessionMaker = Self.deviceSession) {
    self.kind = kind
    makeSession = session
  }

  private static let deviceSession: AppleSessionMaker = { instructions in
    #if canImport(FoundationModels)
    let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
    guard case .available = model.availability else { return nil }
    return DeviceSession(session: LanguageModelSession(model: model, instructions: instructions))
    #else
    return nil
    #endif
  }

  private static func instructions(_ mode: CleanupMode, _ terms: [String]) -> String {
    CleanupPrompt.messages(for: "", mode: mode, vocabulary: terms)[0].content
  }

  /// A dictation has begun: loads Apple's model while the user talks, so the first request does not wait for it, and
  /// makes that request's session ready. Returns at once; if it fails or is late, the request makes its own session as
  /// before. Apple asks for a second or more before the request, and may not load at once for an app in the
  /// background, where v2t is when the keyboard drives it. Nothing for the downloaded model, which
  /// `LocalCleanupService.prewarm` loads.
  @discardableResult func prewarm(terms: [String]) -> Task<Void, Never>? {
    guard kind == .appleIntelligence else { return nil }
    return Task.detached(priority: .utility) { [makeSession, ready] in
      let instructions = Self.instructions(.casual, terms)
      guard let session = makeSession(instructions) else { return }
      session.prewarm(CleanupPrompt.appleFrameStart)
      ready.hold(session, instructions: instructions)
    }
  }

  /// The cleaner for the keyboard's own dictation: Apple's model when the device has it and cleanup is on, except
  /// once the user's picked downloaded model is on the device, which the keyboard cannot run (#343): then none, so
  /// the words as heard plus the dictionary's replacements, as Advanced says. While that model still downloads, the
  /// app cleans with Apple's model, and so does the keyboard.
  static func forKeyboard(_ r: Recommendation, settings: Settings) -> Cleaner? {
    guard settings.cleanupEnabled, r.cleanup == .appleIntelligence else { return nil }
    return settings.localCleanupPicked && settings.localCleanupUsable ? nil : Cleaner(kind: .appleIntelligence)
  }

  /// `mode`: casual (the app's setting, with the spoken-words guard) or strict ("thorough": drops fillers and
  /// false starts, length guard only, as on the Mac), the latter for the cleanup comparison (#122).
  func clean(_ text: String, terms: [String], mode: CleanupMode = .casual) async -> String {
    await cleanReporting(text, terms: terms, mode: mode).text
  }

  /// `clean`, also saying whether the model answered for every chunk: false when one timed out, failed (in
  /// the background Apple rate-limits the model, `LanguageModelError.rateLimited`) or was cancelled and so
  /// kept its words as heard, or when cleanup could not run at all.
  func cleanReporting(_ text: String, terms: [String], mode: CleanupMode = .casual) async -> (text: String, answered: Bool) {
    switch kind {
    case .dictionaryOnly:
      log.info("cleanup skipped: not recommended on this iPhone")
      return (text, false)
    case .localModel:
      guard let run = LocalCleanupHook.run else { log.info("cleanup skipped: the downloaded model is not set up"); return (text, false) }
      return await cleanChunks(text, terms: terms, mode: mode, maxWords: LocalCleanupHook.chunkWords, model: "local") { chunk in
        let r = try await run(chunk, mode)
        return r.capped ? nil : r.text
      }
    case .appleIntelligence:
      let instructions = Self.instructions(mode, terms)
      guard let first = ready.take(instructions) ?? makeSession(instructions) else {
        log.info("cleanup skipped: Apple Intelligence unavailable")
        return (text, false)
      }
      var next: (any AppleSession)? = first
      return await cleanChunks(text, terms: terms, mode: mode, maxWords: V2TCleanup.chunkWords, model: "apple") { chunk in
        // a session remembers what it was asked, so each chunk gets its own
        guard let session = next ?? makeSession(instructions) else { throw CancellationError() }
        next = nil
        let words = chunk.split(separator: " ").count
        return try await withThrowingTaskGroup(of: String.self) { g in
          g.addTask { try await session.respond(to: CleanupPrompt.appleFrame(chunk), maximumTokens: max(64, words * 3)) }
          g.addTask { try await Task.sleep(for: .seconds(30)); throw CancellationError() }
          let first = try await g.next()!
          g.cancelAll()
          return first
        }
      }
    }
  }

  /// Splits `text` into chunks of at most `maxWords` words and cleans each with `answer`, then holds it to the
  /// guards. `answer` throws when the model failed or ran out of time (the chunk is kept as heard and counts as not
  /// answered), and returns nil for an answer cut off at its cap (kept as heard; the model did answer).
  private func cleanChunks(_ text: String, terms: [String], mode: CleanupMode, maxWords: Int, model: String,
                           answer: (String) async throws -> String?) async -> (text: String, answered: Bool) {
    var parts: [String] = []
    var answered = true
    for chunk in chunkText(text, maxWords: maxWords) {
      if Task.isCancelled { parts.append(chunk); answered = false; continue }  // a cancelled run stops asking the model
      let cleaned: String?
      do {
        cleaned = try await answer(chunk)
      } catch {
        parts.append(chunk)
        answered = false
        continue
      }
      let c = cleaned?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if c.isEmpty || !withinLengthGuard(raw: chunk, clean: c, mode: mode, disfluencies: mode == .casual) {
        parts.append(chunk)
      } else {
        parts.append(mode == .casual ? keepSpokenWords(raw: chunk, clean: c, vocabulary: terms, disfluencies: true).text : c)
      }
    }
    let out = parts.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    log.info("cleanup ran (\(model, privacy: .public)): \(parts.count, privacy: .public) chunks, \(terms.count, privacy: .public) terms, changed \(out != text, privacy: .public)")
    return (out, answered)
  }
}
