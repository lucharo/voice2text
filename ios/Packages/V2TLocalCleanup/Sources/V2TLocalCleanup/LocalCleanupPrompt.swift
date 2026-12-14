import V2TCleanup

/// Which cleanup runs in the app. Apple's model stays the default wherever Apple Intelligence is available (Luis,
/// 14 Dec 2026: "put it in advanced, but indeed prefer apple's if any"): the downloaded model runs only once it is
/// on the device, and then when the user picked it or the device has no Apple Intelligence to use instead.
public enum CleanupEngine: String, Sendable, CaseIterable {
  case appleIntelligence, localModel, none

  public static func effective(localPicked: Bool, appleIntelligence: Bool, localReady: Bool) -> CleanupEngine {
    if localReady && (localPicked || !appleIntelligence) { return .localModel }
    return appleIntelligence ? .appleIntelligence : .none
  }
}

/// How the downloaded model is asked to clean one chunk, as measured on the phone (#343): the mode's rules and
/// its first three examples as prior turns (483 tokens with Qwen2.5's chat template for casual), the chunk as the
/// user's turn, chunks of at most 60 words. The dictionary's terms are left out: with them the prompt does not fit
/// the model's 768-token context with a chunk and its answer. They still guide keep_spoken_words, and the
/// replacements still apply after cleanup.
public enum LocalCleanupPrompt {
  public static let chunkWords = 60
  public static let examples = 3

  public static func messages(for chunk: String, mode: CleanupMode) -> [ChatMessage] {
    var m = [ChatMessage(role: "system", content: CleanupPrompt.system(mode))]
    for (raw, clean) in CleanupPrompt.examples(mode).prefix(examples) {
      m.append(ChatMessage(role: "user", content: raw))
      m.append(ChatMessage(role: "assistant", content: clean))
    }
    m.append(ChatMessage(role: "user", content: chunk))
    return m
  }

  /// The most tokens the model may write for a chunk of `words` words after a prompt of `promptTokens`: three per
  /// word and never under 64, as for Apple's model, and never past the context. Nil when the prompt leaves no room
  /// to answer (the chunk is then kept as heard).
  public static func tokenCap(words: Int, promptTokens: Int, context: Int) -> Int? {
    guard promptTokens < context - 1 else { return nil }
    return min(max(64, words * 3), context - promptTokens)
  }
}
