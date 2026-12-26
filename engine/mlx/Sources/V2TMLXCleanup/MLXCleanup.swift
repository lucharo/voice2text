import Foundation
import Hub
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers
import V2TCleanup
import V2TCore

/// A language model on MLX that cleans dictations (`MLXCleanup` in v2t/backends.py). What the prompts of every chunk have in
/// common, the rules, examples and dictionary, is computed once and copied per chunk.
public actor MLXCleanup: CleanupModel {
  private typealias Shared = (mode: CleanupMode, vocabulary: [String], tokens: [Int], cache: [KVCache])
  private let model: ModelContext, eos: Set<Int>
  private var shared: Shared?

  public init(model folder: URL) async throws {
    model = try await loadModel(from: folder, using: QwenTokenizer())
    eos = model.configuration.eosTokenIds.union([model.tokenizer.eosTokenId].compactMap { $0 })
  }

  /// Computes the shared part now rather than in the first cleanup.
  public func prepare(mode: CleanupMode, vocabulary: [String]) throws { _ = try sharedPrompt(mode, vocabulary) }

  /// Brings the model's memory back where macOS compressed it or swapped it out while it sat unused, which the next cleanup
  /// would wait for. Called as a recording starts, so it is over before the words are there. Gives the bytes it covered.
  @discardableResult public func bringBack() -> Int {
    let page = Int(getpagesize())
    return (model.model.parameters().flattened().map(\.1) + (shared?.cache.flatMap(\.state) ?? [])).reduce(0) { total, array in
      let backing = array.asData(access: .noCopy)
      // a cache's array is a part of a larger one: from its first element to its last
      let last = zip(backing.shape, backing.strides).reduce(0) { $0 + ($1.0 - 1) * $1.1 }
      let bytes = backing.data.isEmpty ? 0 : (last + 1) * array.itemSize
      guard bytes >= page else { return total }
      backing.data.withUnsafeBytes { pageIn(UnsafeRawBufferPointer(start: $0.baseAddress, count: bytes)) }
      return total + bytes
    }
  }

  public func reply(to chunk: String, mode: CleanupMode, vocabulary: [String]) throws -> CleanupReply {
    defer { Memory.clearCache() }  // hold the model between cleanups, not what generating freed
    let prompt = try prompt(chunk, mode, vocabulary)
    var shared = try sharedPrompt(mode, vocabulary)
    if !prompt.starts(with: shared.tokens) {  // the template changed (a date in it)
      self.shared = nil
      shared = try sharedPrompt(mode, vocabulary)
    }
    // clean text is about as long as what was said: a model still writing after 1.5 times that and some slack is looping
    let source = model.tokenizer.encode(text: chunk), limit = source.count * 3 / 2 + 64
    let decoder = try Decoder(model.model, shared: shared.tokens, cache: shared.cache, prompt: prompt)
    let tokens = lookupDecode(decoder, source: source, eos: eos, maxTokens: limit)
    return CleanupReply(model.tokenizer.decode(tokenIds: tokens), limited: tokens.count >= limit)
  }

  private func prompt(_ chunk: String, _ mode: CleanupMode, _ vocabulary: [String]) throws -> [Int] {
    let messages = CleanupPrompt.messages(for: chunk, mode: mode, vocabulary: vocabulary)
    return try model.tokenizer.applyChatTemplate(
      messages: messages.map { ["role": $0.role, "content": $0.content] }, tools: nil,
      additionalContext: ["enable_thinking": false])
  }

  private func sharedPrompt(_ mode: CleanupMode, _ vocabulary: [String]) throws -> Shared {
    if let shared, shared.mode == mode, shared.vocabulary == vocabulary { return shared }
    // what the prompts of two unlike chunks have in common
    let tokens = try zip(prompt("alpha one", mode, vocabulary), prompt("beta two three", mode, vocabulary))
      .prefix { $0 == $1 }.map(\.0)
    let cache = try model.model.newCache(parameters: nil)
    if !tokens.isEmpty { run(model.model, tokens, cache) }
    shared = (mode, vocabulary, tokens, cache)
    return shared!
  }
}

/// `#huggingFaceTokenizerLoader` for every model we offer. They share Qwen3.5's tokenizer, but v2t's own calls it by a name from
/// Python that swift-transformers refuses, so each gets the name the others have.
private struct QwenTokenizer: TokenizerLoader {
  func load(from folder: URL) async throws -> any MLXLMCommon.Tokenizer {
    let files = LanguageModelConfigurationFromHub(modelFolder: folder)
    var config: [BinaryDistinctString: Config] = try await files.tokenizerConfig?.get() ?? [:]
    config["tokenizer_class"] = "TokenizersBackend"
    let tokenizer = try await AutoTokenizer.from(tokenizerConfig: Config(config), tokenizerData: files.tokenizerData)
    return #adaptHuggingFaceTokenizer(tokenizer)
  }
}

/// Fills `cache` with `tokens`; the logits are never asked for, so never computed.
private func run(_ model: any LanguageModel, _ tokens: [Int], _ cache: [KVCache]) {
  _ = model(LMInput.Text(tokens: MLXArray(tokens)[.newAxis]), cache: cache, state: nil)
  eval(cache.flatMap(\.state))
}

/// Greedy steps from a copy of the shared prompt's cache. Qwen3.5 mixes attention, whose cache can be trimmed, with linear
/// layers, whose state cannot: undoing a draft trims the first and puts back a saved copy of the second.
private final class Decoder: LookupDecoder {
  private let model: any LanguageModel
  private var cache: [KVCache], saved: [KVCache?] = []
  private(set) var next = 0

  init(_ model: any LanguageModel, shared: [Int], cache sharedCache: [KVCache], prompt: [Int]) throws {
    self.model = model
    var rest = prompt[...]
    if prompt.starts(with: shared) {
      cache = sharedCache.map { $0.copy() }
      rest = prompt[shared.count...]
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
