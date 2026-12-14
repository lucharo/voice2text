import CoreML
import Foundation
import Tokenizers
import V2TCleanup
import os

/// Cleans text with the downloaded model on the Neural Engine, ported from the phone bench's `anemll-prefix` arm
/// (utils/phone_bench/App/AnemllPrefix.swift on pi/v2t-phone-cleanup) without AnemllCore.
///
/// The model is an ANEMLL folder: an embeddings model, FFN chunks whose `infer` (one token) and `prefill` (a batch)
/// functions share one KV state, and an LM head returning the logits in parts (`logits1`...). The state keeps the
/// prompt between chunks: each chunk is prefilled from the first token the cache does not already hold, so the
/// rules and examples, the same for every chunk, are computed once per load. Positions past that point are
/// overwritten as new tokens are written and are never seen before then (the causal mask stops at the current
/// position), so the cached part needs no copying. Prefill runs in batches of the model's batch size, the last one
/// ending just before the prompt's final token (recomputing a few cached tokens rather than padding); that token
/// then goes through `infer` and the LM head, which gives the first word, and decoding is greedy from there.
///
/// Output buffers are made once and reused: without them Core ML allocates every output from an IOSurface pool on
/// each call, which took 97% of the time per token in the bench. Everything runs on one serial queue, off the
/// caller's thread; a cancelled task or the time limit stops a chunk between tokens.
public final class LocalCleanupEngine: @unchecked Sendable {
  public struct Cleaned: Sendable, Equatable {
    public let text: String
    /// The model was still writing at its token cap (or the prompt left it no room), so the text may stop part
    /// way: the caller keeps the chunk as heard.
    public let capped: Bool
    public let promptTokens: Int
    /// Tokens prefilled for this chunk: the rest of the prompt was already in the cache.
    public let prefilled: Int
    public let tokens: Int
  }

  public enum Failure: Error, Equatable {
    case unexpectedModel(String)
    case timedOut
    case notLoaded
    /// The model would not load (damaged files, not enough memory): `clean` stops trying until `load()` succeeds.
    case loadFailed
  }

  public let model: LocalCleanupModel
  public let folder: URL
  private let queue = DispatchQueue(label: "es.luischav.v2t.local-cleanup", qos: .userInitiated)
  /// Only touched on `queue`.
  private var loaded: Loaded?
  /// Bumped by `unload()`: a load that started before it ends without keeping the model.
  private let generation = OSAllocatedUnfairLock(initialState: 0)
  /// The last load failed: `clean` throws `Failure.loadFailed` without trying again, until `load()` succeeds.
  private let failedLoad = OSAllocatedUnfairLock(initialState: false)
  private static let log = Logger(subsystem: "es.luischav.v2t", category: "local-cleanup")

  public init(model: LocalCleanupModel = .qwen25, folder: URL) {
    self.model = model
    self.folder = folder
  }

  /// Loads the tokenizer and models and fills the cache with the casual prompt, unless already loaded. The first
  /// load after a download compiles the model for the Neural Engine (26 s on an iPhone 16 Pro); later ones reuse
  /// that copy (1 to 2.6 s). Returns whether it loaded now; throws `CancellationError` when `unload()` came while it
  /// loaded.
  @discardableResult
  public func load() async throws -> Bool {
    do {
      let loadedNow = try await loadOnce()
      failedLoad.withLock { $0 = false }
      return loadedNow
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      failedLoad.withLock { $0 = true }
      throw error
    }
  }

  /// Whether the last load failed (and `clean` refuses to try again).
  public var loadHasFailed: Bool { failedLoad.withLock { $0 } }

  private func loadOnce() async throws -> Bool {
    let started = generation.withLock { $0 }
    if try await onQueue({ self.loaded != nil }) { return false }
    let tokenizer = try await AutoTokenizer.from(modelFolder: folder)
    return try await onQueue {
      guard self.loaded == nil else { return false }
      guard self.generation.withLock({ $0 }) == started else { throw CancellationError() }
      let t0 = ContinuousClock.now
      let l = try Loaded(model: self.model, folder: self.folder, tokenizer: tokenizer)
      // twice: the first fills the prompt's cache, the second runs a chunk the way every later one will
      let never = CancelFlag()
      _ = try l.clean(Self.warmText, mode: .casual, deadline: .now + .seconds(120), cancelled: never)
      _ = try l.clean(Self.warmText + " today", mode: .casual, deadline: .now + .seconds(120), cancelled: never)
      // unloaded while it loaded: the caller no longer wants it
      guard self.generation.withLock({ $0 }) == started else { throw CancellationError() }
      self.loaded = l
      Self.log.info("loaded in \((ContinuousClock.now - t0).seconds, privacy: .public) s: ctx \(l.ctx), batch \(l.batch)")
      return true
    }
  }

  static let warmText = "um so I think we should uh ship it"

  /// Frees the models' memory, and stops a load under way from keeping them; the next `clean` loads them again.
  public func unload() {
    generation.withLock { $0 += 1 }
    queue.async { self.loaded = nil }
  }

  public func isLoaded() async -> Bool { (try? await onQueue { self.loaded != nil }) ?? false }

  /// Cleans one chunk (at most `LocalCleanupPrompt.chunkWords` words), loading the model first when it is not
  /// loaded; throws `Failure.loadFailed` when it will not load. `timeLimit` counts from when the model starts on the
  /// chunk, not the load.
  public func clean(_ chunk: String, mode: CleanupMode, timeLimit: Duration = .seconds(30)) async throws -> Cleaned {
    // a model that failed to load is not loaded again for every chunk: only an explicit load() retries
    if failedLoad.withLock({ $0 }) { throw Failure.loadFailed }
    do { try await load() } catch is CancellationError { throw CancellationError() } catch { throw Failure.loadFailed }
    let flag = CancelFlag()
    return try await withTaskCancellationHandler {
      try await onQueue {
        guard let l = self.loaded else { throw Failure.notLoaded }
        return try l.clean(chunk, mode: mode, deadline: .now + timeLimit, cancelled: flag)
      }
    } onCancel: {
      flag.cancel()
    }
  }

  private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in
      queue.async { c.resume(with: Swift.Result { try work() }) }
    }
  }
}

/// Set from the cancelling task, read between tokens on the engine's queue.
final class CancelFlag: Sendable {
  private let flag = OSAllocatedUnfairLock(initialState: false)
  func cancel() { flag.withLock { $0 = true } }
  var isCancelled: Bool { flag.withLock { $0 } }
}

/// The loaded models, their shared KV state and what it holds. Used on the engine's queue only.
final class Loaded {
  let embed: MLModel, infer: [MLModel], prefill: [MLModel], head: MLModel
  let state: MLState
  let ctx: Int, batch: Int
  let tokenizer: any Tokenizer
  let eos: Set<Int>
  /// The tokens whose keys and values the state holds, at positions 0..<cached.count.
  var cached: [Int] = []
  var embedOne: [String: Any] = [:], embedBatch: [String: Any] = [:], headOut: [String: Any] = [:]
  var inferOut: [[String: Any]] = [], prefillOut: [[String: Any]] = []

  init(model: LocalCleanupModel, folder: URL, tokenizer: any Tokenizer) throws {
    func load(_ name: String, function: String? = nil) throws -> MLModel {
      let config = MLModelConfiguration()
      config.computeUnits = .cpuAndNeuralEngine
      config.functionName = function
      return try MLModel(contentsOf: folder.appending(path: name), configuration: config)
    }
    embed = try load(model.embeddings)
    infer = try model.chunks.map { try load($0, function: "infer") }
    prefill = try model.chunks.map { try load($0, function: "prefill") }
    head = try load(model.lmHead)
    guard let first = prefill.first else { throw LocalCleanupEngine.Failure.unexpectedModel("no FFN chunks") }
    state = first.makeState()
    guard let mask = infer[0].modelDescription.inputDescriptionsByName["causal_mask"]?.multiArrayConstraint,
          let hidden = infer[0].modelDescription.inputDescriptionsByName["hidden_states"]?.multiArrayConstraint,
          let batchHidden = first.modelDescription.inputDescriptionsByName["hidden_states"]?.multiArrayConstraint
    else { throw LocalCleanupEngine.Failure.unexpectedModel("FFN chunk inputs are not causal_mask and hidden_states") }
    ctx = mask.shape.last!.intValue
    batch = batchHidden.shape[1].intValue
    guard ctx == model.contextLength, batch == model.batchSize else {
      throw LocalCleanupEngine.Failure.unexpectedModel("context \(ctx) and batch \(batch), expected \(model.contextLength) and \(model.batchSize)")
    }
    self.tokenizer = tokenizer
    eos = Set([tokenizer.eosTokenId, tokenizer.convertTokenToId("<|im_end|>"), tokenizer.convertTokenToId("<|endoftext|>")].compactMap { $0 })
    let hiddenSize = hidden.shape.last!.intValue
    embedOne = ["hidden_states": try Self.array([1, 1, hiddenSize], hidden.dataType)]
    embedBatch = ["hidden_states": try Self.array([1, batch, hiddenSize], hidden.dataType)]
    inferOut = try infer.map(Self.outputs)
    prefillOut = try prefill.map(Self.outputs)
    headOut = try Self.outputs(head)
  }

  static func array(_ shape: [Int], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
    try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
  }

  /// One buffer per output of `model`, the shape and type it declares.
  static func outputs(_ model: MLModel) throws -> [String: Any] {
    var d: [String: Any] = [:]
    for (name, desc) in model.modelDescription.outputDescriptionsByName {
      guard let c = desc.multiArrayConstraint else { continue }
      d[name] = try array(c.shape.map(\.intValue), c.dataType)
    }
    return d
  }

  func options(_ backings: [String: Any]) -> MLPredictionOptions {
    let o = MLPredictionOptions()
    o.outputBackings = backings
    return o
  }

  func clean(_ text: String, mode: CleanupMode, deadline: ContinuousClock.Instant, cancelled: CancelFlag) throws -> LocalCleanupEngine.Cleaned {
    let messages: [Message] = LocalCleanupPrompt.messages(for: text, mode: mode).map { ["role": $0.role, "content": $0.content] }
    let toks = try tokenizer.applyChatTemplate(messages: messages)
    let L = toks.count
    let words = text.split(whereSeparator: \.isWhitespace).count
    guard let cap = LocalCleanupPrompt.tokenCap(words: words, promptTokens: L, context: ctx) else {
      return .init(text: text, capped: true, promptTokens: L, prefilled: 0, tokens: 0)
    }
    // positions [p, L-1) are prefilled; the cache already holds the first p tokens
    let p = min(zip(cached, toks).prefix { $0 == $1 }.count, L - 1)
    cached = Array(cached.prefix(p))
    try prefill(toks, from: p, to: L - 1, deadline: deadline, cancelled: cancelled)
    cached = Array(toks.prefix(L - 1))
    var next = try infer(toks[L - 1], at: L - 1)
    cached.append(toks[L - 1])
    var gen: [Int] = []
    while !eos.contains(next), gen.count < cap {
      try check(deadline, cancelled)
      gen.append(next)
      let pos = L - 1 + gen.count
      if gen.count == cap || pos >= ctx { break }
      next = try infer(next, at: pos)
      cached.append(gen.last!)
    }
    let out = tokenizer.decode(tokens: gen, skipSpecialTokens: true).trimmingCharacters(in: .whitespacesAndNewlines)
    return .init(text: out, capped: gen.count >= cap && !eos.contains(next), promptTokens: L, prefilled: L - 1 - p, tokens: gen.count)
  }

  func check(_ deadline: ContinuousClock.Instant, _ cancelled: CancelFlag) throws {
    if cancelled.isCancelled { throw CancellationError() }
    if ContinuousClock.now >= deadline { throw LocalCleanupEngine.Failure.timedOut }
  }

  /// Writes the keys and values of toks[from..<to] into the state, in batches of `batch`.
  func prefill(_ toks: [Int], from: Int, to: Int, deadline: ContinuousClock.Instant, cancelled: CancelFlag) throws {
    var pos = from
    // a batch cannot start before position 0, nor (when short) is it worth one: run single tokens
    if to - from <= 2 || to < batch {
      while pos < to {
        try check(deadline, cancelled)
        try infer(toks[pos], at: pos, logits: false)
        pos += 1
      }
      return
    }
    while pos < to {
      try check(deadline, cancelled)
      let s = min(pos, to - batch)  // the last batch ends at `to`, recomputing tokens already cached
      try prefillBatch(Array(toks[s..<(s + batch)]), at: s)
      pos = s + batch
    }
  }

  func prefillBatch(_ ids: [Int], at start: Int) throws {
    let n = ids.count
    let input = try MLMultiArray(shape: [1, NSNumber(value: n)], dataType: .int32)
    let ip = input.dataPointer.assumingMemoryBound(to: Int32.self)
    for i in 0..<n { ip[i] = Int32(ids[i]) }
    var hidden = try value(embed.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input_ids": input]), options: options(embedBatch)), "hidden_states")
    let posIds = try MLMultiArray(shape: [NSNumber(value: n)], dataType: .int32)
    let pp = posIds.dataPointer.assumingMemoryBound(to: Int32.self)
    for i in 0..<n { pp[i] = Int32(start + i) }
    let mask = try causalMask(rows: n, at: start)
    let cur = try MLMultiArray(shape: [1], dataType: .int32)
    cur[0] = NSNumber(value: start)
    for (i, c) in prefill.enumerated() {
      let f = try MLDictionaryFeatureProvider(dictionary: ["hidden_states": hidden, "position_ids": posIds, "causal_mask": mask, "current_pos": cur])
      hidden = try value(c.prediction(from: f, using: state, options: options(prefillOut[i])), "output_hidden_states")
    }
  }

  /// Runs one token at `pos` through every chunk; with `logits`, also the LM head, returning the greedy next token.
  @discardableResult
  func infer(_ token: Int, at pos: Int, logits: Bool = true) throws -> Int {
    let input = try MLMultiArray(shape: [1, 1], dataType: .int32)
    input[0] = NSNumber(value: token)
    var hidden = try value(embed.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input_ids": input]), options: options(embedOne)), "hidden_states")
    let posIds = try MLMultiArray(shape: [1], dataType: .int32)
    posIds[0] = NSNumber(value: pos)
    let mask = try causalMask(rows: 1, at: pos)
    for (i, c) in infer.enumerated() {
      let f = try MLDictionaryFeatureProvider(dictionary: ["hidden_states": hidden, "position_ids": posIds, "causal_mask": mask, "current_pos": posIds])
      hidden = try value(c.prediction(from: f, using: state, options: options(inferOut[i])), "output_hidden_states")
    }
    guard logits else { return -1 }
    let out = try head.prediction(from: MLDictionaryFeatureProvider(dictionary: ["hidden_states": hidden]), options: options(headOut))
    return try Self.argmax(out)
  }

  func value(_ out: MLFeatureProvider, _ name: String) throws -> MLMultiArray {
    guard let v = out.featureValue(for: name)?.multiArrayValue else { throw LocalCleanupEngine.Failure.unexpectedModel("no \(name) output") }
    return v
  }

  /// The highest logit across the LM head's parts (`logits1`, `logits2`, ... in vocabulary order).
  static func argmax(_ out: MLFeatureProvider) throws -> Int {
    var best = -Float.infinity, bestIdx = -1, offset = 0, k = 1
    while let part = out.featureValue(for: "logits\(k)")?.multiArrayValue {
      let n = part.count
      if part.dataType == .float16 {
        let p = part.dataPointer.assumingMemoryBound(to: Float16.self)
        for i in 0..<n where Float(p[i]) > best { best = Float(p[i]); bestIdx = offset + i }
      } else {
        for i in 0..<n where part[i].floatValue > best { best = part[i].floatValue; bestIdx = offset + i }
      }
      offset += n
      k += 1
    }
    guard bestIdx >= 0 else { throw LocalCleanupEngine.Failure.unexpectedModel("the LM head returned no logits1...") }
    return bestIdx
  }

  /// Row i of `rows` sees positions 0...start+i.
  func causalMask(rows: Int, at start: Int) throws -> MLMultiArray {
    let mask = try MLMultiArray(shape: [1, 1, NSNumber(value: rows), NSNumber(value: ctx)], dataType: .float16)
    let p = mask.dataPointer.assumingMemoryBound(to: Float16.self)
    let negInf = Float16(-Float.infinity)
    for i in 0..<rows {
      let visible = min(start + i, ctx - 1)
      for j in 0..<ctx { p[i * ctx + j] = j <= visible ? 0 : negInf }
    }
    return mask
  }
}

extension Duration {
  var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
