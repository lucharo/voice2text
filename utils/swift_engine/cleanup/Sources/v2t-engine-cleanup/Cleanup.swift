import Engine
import Foundation
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers
import V2TCleanup
import V2TCore

/// `MLXCleanup` of v2t/backends.py: the dictation in chunks through the model, its guards, and the prompt every
/// chunk shares computed once per mode.
final class Cleanup {
  let model: ModelContext, mode: CleanupMode, vocabulary: [String]
  private var prefix: (tokens: [Int], cache: [KVCache])

  init(model folder: URL, mode: CleanupMode, vocabulary: [String]) async throws {
    model = try await loadModel(from: folder, using: #huggingFaceTokenizerLoader())
    (self.mode, self.vocabulary) = (mode, vocabulary)
    prefix = ([], try model.model.newCache(parameters: nil))
    // what the prompts of two unlike chunks have in common
    let tokens = try zip(prompt("alpha one"), prompt("beta two three")).prefix { $0 == $1 }.map(\.0)
    if !tokens.isEmpty {
      run(model.model, tokens, prefix.cache)
      prefix.tokens = tokens
    }
  }

  func clean(_ text: String) throws -> [String: Any] {
    defer { Memory.clearCache() }  // hold the model between cleanups, not what generating it freed
    var parts: [String] = [], limited = 0, guarded = 0, counts = SpokenWordCounts()
    for chunk in chunkText(text) {
      let (reply, stopped) = try generate(chunk)
      let cleaned = reply.trimmingCharacters(in: .whitespacesAndNewlines)
      if stopped {
        limited += 1
        parts.append(chunk)
      } else if cleaned.isEmpty || !withinLengthGuard(raw: chunk, clean: cleaned, mode: mode, disfluencies: mode == .casual) {
        guarded += 1
        parts.append(chunk)
      } else if mode == .casual {
        let kept = keepSpokenWords(raw: chunk, clean: cleaned, vocabulary: vocabulary, disfluencies: true)
        parts.append(kept.text)
        counts.restored += kept.counts.restored
        counts.reverted += kept.counts.reverted
        counts.removed += kept.counts.removed
      } else {
        parts.append(cleaned)
      }
    }
    return [
      "clean": parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines),
      "stats": [
        "chunks": parts.count, "limited": limited, "guarded": guarded, "restored": counts.restored,
        "reverted": counts.reverted, "removed": counts.removed,
      ],
    ]
  }

  private func prompt(_ chunk: String) throws -> [Int] {
    let messages = CleanupPrompt.messages(for: chunk, mode: mode, vocabulary: vocabulary)
    return try model.tokenizer.applyChatTemplate(
      messages: messages.map { ["role": $0.role, "content": $0.content] }, tools: nil,
      additionalContext: ["enable_thinking": false])
  }

  /// The model's reply, and whether it was still writing at the limit: 1.5 times the input plus slack is looping.
  private func generate(_ chunk: String) throws -> (text: String, stopped: Bool) {
    let source = model.tokenizer.encode(text: chunk), limit = source.count * 3 / 2 + 64
    let decoder = try Decoder(model.model, prefix: prefix, prompt: prompt(chunk))
    let tokens = lookupDecode(decoder, source: source, eos: eos, maxTokens: limit)
    return (model.tokenizer.decode(tokenIds: tokens), tokens.count >= limit)
  }

  private lazy var eos = model.configuration.eosTokenIds.union([model.tokenizer.eosTokenId].compactMap { $0 })
}

/// Fills `cache` with `tokens`; the logits are never asked for, so never computed.
private func run(_ model: any LanguageModel, _ tokens: [Int], _ cache: [KVCache]) {
  _ = model(LMInput.Text(tokens: MLXArray(tokens)[.newAxis]), cache: cache, state: nil)
  eval(cache.flatMap(\.state))
}

/// Greedy steps from a copy of the prefix's cache. Qwen3.5 mixes attention, whose cache can be trimmed, with linear
/// layers, whose state cannot: undoing a draft trims the first and puts back a saved copy of the second.
private final class Decoder: LookupDecoder {
  private let model: any LanguageModel
  private var cache: [KVCache], saved: [KVCache?] = []
  private(set) var next = 0

  init(_ model: any LanguageModel, prefix: (tokens: [Int], cache: [KVCache]), prompt: [Int]) throws {
    self.model = model
    var rest = prompt[...]
    if prompt.starts(with: prefix.tokens) {
      cache = prefix.cache.map { $0.copy() }
      rest = prompt[prefix.tokens.count...]
    } else {
      cache = try model.newCache(parameters: nil)
    }
    if rest.count > 1 { run(model, Array(rest.dropLast()), cache) }
    next = feed([rest.last!]).last!
  }

  func feed(_ tokens: [Int]) -> [Int] {
    let logits = model(LMInput.Text(tokens: MLXArray(tokens)[.newAxis]), cache: cache, state: nil).logits
    return argMax(logits[0], axis: -1).asArray(Int32.self).map(Int.init)
  }

  func checkpoint() { saved = cache.map { $0 is KVCacheSimple ? nil : $0.copy() } }

  func rollback(fed: Int) {
    for (at, copy) in saved.enumerated() {
      if let copy { cache[at] = copy } else { cache[at].trim(fed) }
    }
  }
}
