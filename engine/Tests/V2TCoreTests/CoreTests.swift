import Foundation
import Testing
import V2TCleanup
import V2TPieces

@testable import V2TCore

/// golden.json holds what 0.9.1, the last version in Python, did with the same made-up inputs.
struct Golden: Decodable {
  struct Pieces: Decodable { let stretches: [[Int]], ends: [Int] }
  struct TDT: Decodable { let answers: [[[Int]]], tokens: [Int], fed: [Int], text: String }
  struct Favoured: Decodable {
    struct Frame: Decodable { let scores: [String: Double], after: [String: [String: Double]] }
    let frames: [Frame], terms: [String], limit: Double, stays: Bool, tokens: [Int], text: String, asked: [Int]
  }
  struct Lookup: Decodable { let source: [Int], script: [Int], limit: Int, tokens: [Int], calls: [[Int]] }
  struct Cleanup: Decodable {
    struct Reply: Decodable { let text: String, limited: Bool }
    let text: String, mode: String, vocabulary: [String], chunks: [String], replies: [Reply], clean: String
    let stats: [String: Int]
  }
  struct Ollama: Decodable { let chunk: String, mode: String, vocabulary: [String], request: String }
  let pieces: [Pieces], tdt: [TDT], favoured: [Favoured], pieces_favoured: [String], lookup: [Lookup], cleanup: [Cleanup]
  let ollama: [Ollama], vocab: [String: String]

  static let shared = try! JSONDecoder().decode(
    Golden.self, from: Data(contentsOf: Bundle.module.url(forResource: "golden", withExtension: "json")!))
}

/// The noise golden.json was made with.
private func noise(_ stretches: [[Int]]) -> [Float] {
  var x = 1
  return stretches.flatMap { stretch in
    (0..<stretch[0]).map { _ in
      x = (x * 1_103_515_245 + 12_345) % (1 << 31)
      return Float((x >> 16) % (2 * stretch[1] + 1) - stretch[1]) / 32_768
    }
  }
}

/// The model golden.json was made with: it writes `script` then ends the text, answering -1 once it was fed anything else.
private final class Scripted: LookupDecoder {
  let script: [Int]
  var seen: [Int] = [], saved: [Int] = [], calls: [[Int]] = []
  var next: Int { script[0] }
  init(_ script: [Int]) { self.script = script + [0] }
  func feed(_ tokens: [Int]) -> [Int] {
    calls.append(tokens)
    return tokens.map { token in
      seen.append(token)
      return seen.count < script.count && seen == Array(script.prefix(seen.count)) ? script[seen.count] : -1
    }
  }
  func checkpoint() { saved = seen }
  func rollback(fed: Int) { seen = saved }
}

/// Remembers how long each piece was and names them in order.
private actor Counting: SpeechModel {
  nonisolated let cutter = PieceCutter.mac
  var lengths: [Int] = []
  func transcribe(_ samples: [Float]) -> String {
    lengths.append(samples.count)
    return " piece \(lengths.count) "
  }
  func favour(_ terms: [String]) {}
}

/// Gives `replies` in order; past the last one it fails.
private actor Replying: CleanupModel {
  let replies: [CleanupReply]
  var chunks: [String] = [], modes: Set<CleanupMode> = [], vocabularies: Set<[String]> = []
  init(_ replies: [CleanupReply]) { self.replies = replies }
  struct NoMore: Error {}
  func reply(to chunk: String, mode: CleanupMode, vocabulary: [String]) throws -> CleanupReply {
    chunks.append(chunk)
    modes.insert(mode)
    vocabularies.insert(vocabulary)
    guard chunks.count <= replies.count else { throw NoMore() }
    return replies[chunks.count - 1]
  }
}

@Test func cutsARecordingWherePythonDoes() {
  for recording in Golden.shared.pieces {
    let found = PieceCutter.mac.ranges(in: noise(recording.stretches))
    #expect(found.map(\.upperBound) == recording.ends)
    #expect(found.map(\.lowerBound) == [0] + recording.ends.dropLast())
  }
  #expect(PieceCutter.mac.ranges(in: []) == [])
}

@Test func decodesADictationInTheSamePiecesWhileItIsRecorded() async throws {
  for recording in Golden.shared.pieces {
    let model = Counting(), dictation = model.dictation(), samples = noise(recording.stretches)
    for start in stride(from: 0, to: samples.count, by: 50_000) {
      await dictation.add(Array(samples[start..<min(start + 50_000, samples.count)]))
    }
    let (text, report) = try await dictation.finish(samples)
    let ends = recording.ends, lengths: [Int] = zip(ends, [0] + ends).map { $0 - $1 }
    #expect(await model.lengths == lengths)
    #expect(text == ends.indices.map { "piece \($0 + 1)" }.joined(separator: " "))
    #expect(report.piecesWhileRecording == ends.count - 1)
    #expect(report.piecesAtFinish == 1)
    #expect(!report.fellBack)
  }
}

@Test func givesAPieceTooShortToHearSilenceAfterIt() {
  #expect(padded([0.5, 0.25]) == [0.5, 0.25] + [Float](repeating: 0, count: 7_998))
  let piece = [Float](repeating: 0.5, count: 8_001)
  #expect(padded(piece[...]) == piece)
}

@Test func decodesTokensAsPythonDoes() {
  let golden = Golden.shared, vocab = Dictionary(uniqueKeysWithValues: golden.vocab.map { (Int($0)!, $1) })
  for spoken in golden.tdt {
    var left = spoken.answers, fed: [Int] = []
    let tokens = tdtGreedy(frames: spoken.answers.count, start: ()) { frame, _ in
      let answer = left[frame].count > 1 ? left[frame].removeFirst() : left[frame][0]
      return SpeechStep(answer[0], answer[1])
    } predict: { token, _ in fed.append(token) }
    #expect(tokens == spoken.tokens)
    #expect(fed == spoken.fed)
    #expect(detokenize(tokens, vocab) == spoken.text)
  }
}

@Test func writesTheDictionarysWordsWherePythonDoes() {
  let golden = Golden.shared, vocab = Dictionary(uniqueKeysWithValues: golden.pieces_favoured.enumerated().map { ($0, $1) })
  // pieces are told apart by their exact code points, as in Python: "é" is there written both ways
  let ids = Dictionary(uniqueKeysWithValues: vocab.map { (Array($1.unicodeScalars), $0) })
  for spoken in golden.favoured {
    var asked: [Int] = []
    let terms = FavouredTerms(spoken.terms, vocab: vocab, limit: spoken.limit)
    let tokens = tdtGreedy(frames: spoken.frames.count, start: "", maxSymbols: 3, favoured: terms) { frame, before in
      asked.append(frame)
      let scores = spoken.frames[frame].after[before] ?? spoken.frames[frame].scores
      let ranked = scores.map { (token: ids[Array($0.unicodeScalars)] ?? 8192, logit: $1) }.sorted { $0.logit > $1.logit }
      return SpeechStep(ranked[0].token, spoken.stays && ranked[0].token != 8192 ? 0 : 1, candidates: ranked)
    } predict: { token, _ in vocab[token] ?? "" }
    #expect(tokens == spoken.tokens, "\(spoken.terms)")
    #expect(detokenize(tokens, vocab) == spoken.text)
    #expect(asked == spoken.asked, "\(spoken.terms)")
  }
}

@Test func draftsFromTheDictationAsPythonDoes() {
  for cleaned in Golden.shared.lookup {
    let model = Scripted(cleaned.script)
    #expect(lookupDecode(model, source: cleaned.source, eos: [0], maxTokens: cleaned.limit) == cleaned.tokens)
    #expect(model.calls == cleaned.calls)
  }
}

@Test func holdsACleanupToWhatWasSaidAsPythonDoes() async throws {
  for dictated in Golden.shared.cleanup {
    let model = Replying(dictated.replies.map { CleanupReply($0.text, limited: $0.limited) })
    let mode = try #require(CleanupMode(rawValue: dictated.mode))
    let (text, report) = await model.clean(dictated.text, mode: mode, vocabulary: dictated.vocabulary)
    #expect(text == dictated.clean)
    #expect(await model.chunks == dictated.chunks)
    #expect(await model.modes == (dictated.chunks.isEmpty ? [] : [mode]))
    #expect(await model.vocabularies == (dictated.chunks.isEmpty ? [] : [dictated.vocabulary]))
    #expect(
      [
        "chunks": report.chunks, "limited": report.limited, "guarded": report.guarded, "restored": report.words.restored,
        "reverted": report.words.reverted, "removed": report.words.removed,
      ] == dictated.stats)
    #expect(report.failed == 0)
  }
}

@Test func keepsTheWordsAsHeardWhereTheModelFails() async {
  let first = String(repeating: "one two three four. ", count: 30).trimmingCharacters(in: .whitespaces)
  let model = Replying([CleanupReply(first.replacingOccurrences(of: "one", with: "One"))])
  let (text, report) = await model.clean(first + " five six.", mode: .strict)
  #expect(text == first.replacingOccurrences(of: "one", with: "One") + " five six.")
  #expect(report == CleanupReport(chunks: 2, failed: 1, failure: "NoMore()"))
}

@Test func asksTheModelNothingMoreOnceCancelled() async {
  let model = Replying([CleanupReply("Hello.")])
  let task = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return await model.clean("hello", mode: .strict)
  }
  let (text, report) = await task.value
  #expect(text == "hello")
  #expect(report == CleanupReport(chunks: 1, failed: 1, failure: "CancellationError()"))
  #expect(await model.chunks == [])
}

@Test func bringsBackEveryPageOfItsMemory() throws {
  let page = Int(getpagesize())
  let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 * page, alignment: page)
  defer { memory.deallocate() }
  memory.initializeMemory(as: UInt8.self, repeating: 0)
  // from the middle of the first page into the last
  let start = page / 2, part = UnsafeRawBufferPointer(rebasing: memory[start..<3 * page + 1])

  var locked: [Range<Int>] = [], read: [Int] = []
  func check(allowed: Bool) {
    pageIn(part) { from, count in
      let at = from - UnsafeRawPointer(memory.baseAddress!)
      locked.append(at..<at + count)
      return allowed
    } read: {
      read.append($0 - UnsafeRawPointer(memory.baseAddress!))
      return 0
    }
  }
  check(allowed: true)
  #expect(locked == [0..<3 * page + 1] && read.isEmpty)

  check(allowed: false)
  #expect(read == [start, page, 2 * page, 3 * page])
}
