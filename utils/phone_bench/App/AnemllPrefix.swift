// Cleanup with an ANEMLL-converted LLM on the Neural Engine, keeping the prompt's KV cache between
// dictations (#343): the levers #92 measured on the Mac, run on the phone.
import AVFoundation
import CoreML
import Foundation
import UIKit
import AnemllCore

/// An ANEMLL model folder (chunked FFN with `prefill` and `infer` functions sharing one KV state, a split
/// LM head returning logits) driven here rather than by AnemllCore's InferenceManager, which starts every
/// generation from position 0. Each chunk is prefilled from the first token that differs from what the KV
/// cache already holds, so the system prompt and examples, identical for every dictation, are computed once
/// per load. Positions past that point are overwritten as the new tokens are written and are never visible
/// before then (the causal mask stops at the current position), so the cached prefix needs no copying.
///
/// Prefill runs in fixed batches of the model's batch size, the last one aligned to end just before the
/// prompt's final token (recomputing a few tokens the cache already holds rather than padding); that final
/// token then goes through `infer` with the LM head, which gives the first word.
///
/// Options: `prompt: <file>` (ChatPrompt, as for the mlx arm) instead of the bundled chat.json;
/// `chunk_words: <n>` cleans the item's `chunks_by[n]` instead of `chunks` (a smaller context needs smaller
/// chunks); `reuse: "false"` prefills the whole prompt for every chunk, the before for this lever;
/// `speech: "true"` also keeps the bundled Parakeet Core ML model loaded, so `mb` covers both;
/// `keepalive: "audio"` plays silence while loaded, so iOS keeps the app running in the background as it
/// keeps v2t running while it records, and rows say whether they ran in the background.
final class AnemllPrefixCleanup: Arm, @unchecked Sendable {
  let set = ItemSet.cleanup
  let dir: URL, chat: ChatPrompt, chunkWords: String?, reuse: Bool, withSpeech: Bool, keepAlive: Bool
  var tokenizer: AnemllCore.Tokenizer?
  var models: LoadedModels?
  var state: MLState?
  var ctx = 0, batch = 0
  /// The tokens whose keys and values the state holds, at positions 0..<cached.count.
  var cached: [Int] = []
  var speech: ParakeetCoreML?
  var silence: SilentAudio?
  /// Output buffers made once and reused: without them Core ML allocates every output from an IOSurface pool on
  /// each call, which took 97% of the Simulator's time per token (AnemllCore's InferenceManager keeps them too).
  var embedOne: [String: Any] = [:], embedBatch: [String: Any] = [:], head: [String: Any] = [:]
  var inferOut: [[String: Any]] = [], prefillOut: [[String: Any]] = []

  init(dir: URL, name: String, chat: ChatPrompt?, options: [String: String]) throws {
    self.dir = dir
    if let c = chat { self.chat = c } else {
      let p = try CleanupPrompt(model: name)
      self.chat = ChatPrompt(system: p.system, examples: p.examples)
    }
    chunkWords = options["chunk_words"]
    reuse = options["reuse"] != "false"
    withSpeech = options["speech"] == "true"
    keepAlive = options["keepalive"] == "audio"
  }

  func load() async throws -> [String: Any] {
    _ = AppState.shared  // start following app-state changes before the first row
    if keepAlive { silence = try SilentAudio() }
    if withSpeech {
      let p = ParakeetCoreML()
      _ = try await p.load()
      speech = p
    }
    let config = try YAMLConfig.load(from: dir.appendingPathComponent("meta.yaml").path)
    guard !config.isMonolithic, !config.argmaxInModel else { throw BenchError("anemll-prefix needs a chunked model whose LM head returns logits") }
    tokenizer = try await AnemllCore.Tokenizer(modelPath: config.tokenizerModel, template: "qwen", debugLevel: 0)
    let t0 = ContinuousClock.now
    let m = try await ModelLoader(progressDelegate: nil).loadModel(from: config)
    let modelsS = (ContinuousClock.now - t0).seconds
    models = m
    ctx = config.contextLength
    batch = config.batchSize
    state = m.ffnChunks[0].prefillModel.makeState()
    try makeBackings(m)
    // twice: the first fills the prompt's cache, the second runs a chunk the way every later one will
    let w1 = try clean(warmText), w2 = try clean(warmText + " today")
    return ["ctx": ctx, "batch": batch, "chunks": m.ffnChunks.count, "models_s": modelsS, "speech_loaded": withSpeech,
            "keepalive": keepAlive, "reuse": reuse, "prompt_tokens": w1.promptTokens, "warm_prefill": [w1.prefilled, w2.prefilled]]
  }

  func makeBackings(_ m: LoadedModels) throws {
    func array(_ shape: [Int], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
      try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
    }
    func outputs(_ model: MLModel) throws -> [String: Any] {
      var d: [String: Any] = [:]
      for (name, desc) in model.modelDescription.outputDescriptionsByName {
        guard let c = desc.multiArrayConstraint else { continue }
        d[name] = try array(c.shape.map(\.intValue), c.dataType)
      }
      return d
    }
    guard let c = m.ffnChunks[0].inferModel.modelDescription.inputDescriptionsByName["hidden_states"]?.multiArrayConstraint else {
      throw BenchError("FFN chunk has no hidden_states input")
    }
    let hiddenSize = c.shape.last!.intValue
    embedOne = ["hidden_states": try array([1, 1, hiddenSize], c.dataType)]
    embedBatch = ["hidden_states": try array([1, batch, hiddenSize], c.dataType)]
    inferOut = try m.ffnChunks.map { try outputs($0.inferModel) }
    prefillOut = try m.ffnChunks.map { try outputs($0.prefillModel) }
    head = try outputs(m.lmheadModel!)
  }

  func options(_ backings: [String: Any]) -> MLPredictionOptions {
    let o = MLPredictionOptions()
    o.outputBackings = backings
    return o
  }

  struct Cleaned { let text: String; let ttft: Double; let tokens: Int; let limited: Bool; let promptTokens: Int; let prefilled: Int; let error: String? }

  func clean(_ text: String) throws -> Cleaned {
    let tok = tokenizer!
    var msgs: [AnemllCore.Tokenizer.ChatMessage] = [.system(chat.system)]
    for e in chat.examples { msgs.append(.user(e[0])); msgs.append(.assistant(e[1])) }
    msgs.append(.user(text))
    let toks = tok.applyChatTemplate(input: msgs, addGenerationPrompt: true)
    let L = toks.count
    guard L < ctx - 1 else { return Cleaned(text: text, ttft: 0, tokens: 0, limited: true, promptTokens: L, prefilled: 0, error: "prompt of \(L) tokens fills the \(ctx)-token context") }
    let words = text.split(separator: " ").count
    let cap = min(max(64, words * 3), ctx - L)
    let start = ContinuousClock.now
    // positions [p, L-1) are prefilled; the cache already holds the first p tokens
    var p = reuse ? zip(cached, toks).prefix { $0 == $1 }.count : 0
    p = min(p, L - 1)
    cached = Array(cached.prefix(p))
    let prefilled = L - 1 - p
    try prefill(toks, from: p, to: L - 1)
    cached = Array(toks.prefix(L - 1))
    var next = try infer(toks[L - 1], at: L - 1)
    cached.append(toks[L - 1])
    let ttft = (ContinuousClock.now - start).seconds
    var gen: [Int] = []
    let eos = Set(tok.eosTokenIds)
    while !eos.contains(next), gen.count < cap {
      gen.append(next)
      let pos = L - 1 + gen.count
      if gen.count == cap || pos >= ctx { break }
      next = try infer(next, at: pos)
      cached.append(gen.last!)
    }
    let out = CleanupPrompt.stripThink(tok.decode(tokens: gen))
    return Cleaned(text: out, ttft: ttft, tokens: gen.count, limited: gen.count >= cap && !eos.contains(next),
                   promptTokens: L, prefilled: prefilled, error: nil)
  }

  /// Writes the keys and values of toks[from..<to] into the state, in batches of `batch`.
  func prefill(_ toks: [Int], from: Int, to: Int) throws {
    var pos = from
    // a batch cannot start before position 0, nor (when short) is it worth one: run single tokens
    if to - from <= 2 || to < batch {
      while pos < to { _ = try infer(toks[pos], at: pos, logits: false); pos += 1 }
      return
    }
    while pos < to {
      let s = min(pos, to - batch)  // the last batch ends at `to`, recomputing tokens already cached
      try prefillBatch(Array(toks[s..<(s + batch)]), at: s)
      pos = s + batch
    }
  }

  func prefillBatch(_ ids: [Int], at start: Int) throws {
    let m = models!, n = ids.count
    let input = try MLMultiArray(shape: [1, NSNumber(value: n)], dataType: .int32)
    let ip = input.dataPointer.assumingMemoryBound(to: Int32.self)
    for i in 0..<n { ip[i] = Int32(ids[i]) }
    var hidden = try m.embedModel!.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input_ids": input]), options: options(embedBatch))
      .featureValue(for: "hidden_states")!.multiArrayValue!
    let posIds = try MLMultiArray(shape: [NSNumber(value: n)], dataType: .int32)
    let pp = posIds.dataPointer.assumingMemoryBound(to: Int32.self)
    for i in 0..<n { pp[i] = Int32(start + i) }
    let mask = try causalMask(rows: n, at: start)
    let cur = try MLMultiArray(shape: [1], dataType: .int32)
    cur[0] = NSNumber(value: start)
    for (i, c) in m.ffnChunks.enumerated() {
      let f = try MLDictionaryFeatureProvider(dictionary: ["hidden_states": hidden, "position_ids": posIds, "causal_mask": mask, "current_pos": cur])
      hidden = try c.prefillModel.prediction(from: f, using: state!, options: options(prefillOut[i])).featureValue(for: "output_hidden_states")!.multiArrayValue!
    }
  }

  /// Runs one token at `pos` through every chunk; with `logits`, also the LM head, returning the greedy next token.
  @discardableResult
  func infer(_ token: Int, at pos: Int, logits: Bool = true) throws -> Int {
    let m = models!
    let input = try MLMultiArray(shape: [1, 1], dataType: .int32)
    input[0] = NSNumber(value: token)
    var hidden = try m.embedModel!.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input_ids": input]), options: options(embedOne))
      .featureValue(for: "hidden_states")!.multiArrayValue!
    let posIds = try MLMultiArray(shape: [1], dataType: .int32)
    posIds[0] = NSNumber(value: pos)
    let mask = try causalMask(rows: 1, at: pos)
    for (i, c) in m.ffnChunks.enumerated() {
      let f = try MLDictionaryFeatureProvider(dictionary: ["hidden_states": hidden, "position_ids": posIds, "causal_mask": mask, "current_pos": posIds])
      hidden = try c.inferModel.prediction(from: f, using: state!, options: options(inferOut[i])).featureValue(for: "output_hidden_states")!.multiArrayValue!
    }
    guard logits else { return -1 }
    let out = try m.lmheadModel!.prediction(from: MLDictionaryFeatureProvider(dictionary: ["hidden_states": hidden]), options: options(head))
    return try Self.argmax(out)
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
      offset += n; k += 1
    }
    guard bestIdx >= 0 else { throw BenchError("LM head returned no logits1...") }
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

  func process(_ item: Item) async throws -> [String: Any] {
    let chunks = chunkWords.flatMap { item.chunksBy[$0] } ?? item.chunks
    var outs: [String] = [], secs: [Double] = [], ttfts: [Double] = [], lims: [Bool] = [], pre: [Int] = [], errs: [String] = []
    var toks = 0
    let bg = AppState.shared.background
    for c in chunks {
      let t = ContinuousClock.now
      let r = try clean(c)
      outs.append(r.error == nil ? r.text : c); toks += r.tokens; lims.append(r.limited); pre.append(r.prefilled)
      secs.append((ContinuousClock.now - t).seconds); ttfts.append(r.ttft)
      if let e = r.error { errs.append(e) }
    }
    return ["clean": outs.joined(separator: " "), "ttft": ttfts.first ?? 0, "tokens": toks, "limited": lims.filter { $0 }.count,
            "chunks": chunks.count, "errors": errs, "chunk_in": chunks, "chunk_out": outs, "chunk_s": secs, "chunk_ttft": ttfts,
            "chunk_limited": lims, "chunk_prefilled": pre, "background": bg || AppState.shared.background]
  }

  func unload() {
    models = nil; state = nil; tokenizer = nil; cached = []
    embedOne = [:]; embedBatch = [:]; head = [:]; inferOut = []; prefillOut = []
    speech?.unload(); speech = nil
    silence?.stop(); silence = nil
  }
}

/// Whether the app is in the background, kept current from the app-state notifications for rows to read.
final class AppState: @unchecked Sendable {
  static let shared = AppState()
  private let lock = NSLock()
  private var bg = false
  private var observers: [NSObjectProtocol] = []
  var background: Bool { lock.lock(); defer { lock.unlock() }; return bg }
  private init() {
    let nc = NotificationCenter.default
    observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in self?.set(true) })
    observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in self?.set(false) })
  }
  private func set(_ v: Bool) { lock.lock(); bg = v; lock.unlock() }
}

/// Plays silence, mixed with other audio, so iOS keeps the app running in the background (the `audio`
/// background mode), as it keeps v2t running while it records.
final class SilentAudio {
  let engine = AVAudioEngine()
  let player = AVAudioPlayerNode()
  init() throws {
    try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
    try AVAudioSession.sharedInstance().setActive(true)
    let fmt = engine.outputNode.inputFormat(forBus: 0)
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(fmt.sampleRate))!
    buf.frameLength = buf.frameCapacity  // zero-filled: one second of silence
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: fmt)
    try engine.start()
    player.scheduleBuffer(buf, at: nil, options: .loops)
    player.play()
  }
  func stop() {
    player.stop(); engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
