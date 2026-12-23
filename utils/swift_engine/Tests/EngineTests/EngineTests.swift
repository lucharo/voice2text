import AVFoundation
import CoreML
import XCTest

@testable import Engine

/// golden.json holds what v2t's Python does with the same made-up inputs (golden.py).
private struct Golden: Decodable {
  struct Pieces: Decodable { let stretches: [[Int]], ends: [Int] }
  struct TDT: Decodable { let answers: [[[Int]]], tokens: [Int], fed: [Int], text: String }
  struct Lookup: Decodable { let source: [Int], script: [Int], limit: Int, tokens: [Int], calls: [[Int]] }
  let pieces: [Pieces], tdt: [TDT], lookup: [Lookup], vocab: [String: String]
}

/// golden.py's `Scripted`: a model that writes `script` then ends the text, answering -1 once it was fed anything else.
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

final class EngineTests: XCTestCase {
  private let golden = try! JSONDecoder().decode(
    Golden.self, from: Data(contentsOf: Bundle.module.url(forResource: "golden", withExtension: "json")!))

  func testCutsRecordingsWherePythonDoes() {
    for recording in golden.pieces {
      let samples = noise(recording.stretches), found = pieces(samples)
      XCTAssertEqual(found.map(\.upperBound), recording.ends)
      XCTAssertEqual(found.map(\.lowerBound), [0] + recording.ends.dropLast())
    }
    XCTAssertEqual(pieces([]), [])
  }

  func testDecodesTokensAsPythonDoes() {
    let vocab = Dictionary(uniqueKeysWithValues: golden.vocab.map { (Int($0)!, $1) })
    for spoken in golden.tdt {
      var left = spoken.answers, fed: [Int] = []
      let tokens = tdtGreedy(frames: spoken.answers.count) { frame in
        let answer = left[frame].count > 1 ? left[frame].removeFirst() : left[frame][0]
        return (answer[0], answer[1])
      } predict: { fed.append($0) }
      XCTAssertEqual(tokens, spoken.tokens)
      XCTAssertEqual(fed, spoken.fed)
      XCTAssertEqual(detokenize(tokens, vocab), spoken.text)
    }
  }

  func testDraftsFromTheDictationAsPythonDoes() {
    for cleaned in golden.lookup {
      let model = Scripted(cleaned.script)
      XCTAssertEqual(lookupDecode(model, source: cleaned.source, eos: [0], maxTokens: cleaned.limit), cleaned.tokens)
      XCTAssertEqual(model.calls, cleaned.calls)
    }
  }

  func testTakesFramesFromAnArrayWithPaddedRows() throws {
    var padded: [Float] = [1, 2, 3, -1, 4, 5, 6, -1]  // two channels of three frames, each row padded to four
    try padded.withUnsafeMutableBytes { bytes in
      let source = try MLMultiArray(
        dataPointer: bytes.baseAddress!, shape: [1, 2, 3], dataType: .float32, strides: [8, 4, 1])
      let taken = try pick(source, frames: 1..<3)
      XCTAssertEqual(taken.shape, [1, 2, 2])
      XCTAssertEqual((0..<4).map { taken[$0].floatValue }, [2, 3, 5, 6])
      XCTAssertThrowsError(try pick(source, frames: 2..<4))
    }
  }

  func testReads16kHzFilesOnlyAndAveragesTheirChannels() throws {
    let left = noise([[16_000, 3000]]), silent = [Float](repeating: 0, count: 16_000)
    XCTAssertEqual(try readAudio(wav([left], rate: 16_000)), left)
    XCTAssertEqual(try readAudio(wav([left, silent], rate: 16_000)), left.map { $0 / 2 })
    XCTAssertEqual(try readAudio(wav([[]], rate: 16_000)), [])
    XCTAssertThrowsError(try readAudio(wav([left], rate: 48_000)))
  }

  private func noise(_ stretches: [[Int]]) -> [Float] {
    var x = 1
    return stretches.flatMap { stretch in
      (0..<stretch[0]).map { _ in
        x = (x * 1_103_515_245 + 12_345) % (1 << 31)
        return Float((x >> 16) % (2 * stretch[1] + 1) - stretch[1]) / 32_768
      }
    }
  }

  /// A 16-bit WAV of `channels`, deleted after the test.
  private func wav(_ channels: [[Float]], rate: Double) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
    addTeardownBlock { try FileManager.default.removeItem(at: url) }
    let file = try AVAudioFile(
      forWriting: url,
      settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels.count,
        AVLinearPCMBitDepthKey: 16,
      ])
    let frames = AVAudioFrameCount(channels[0].count)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames), frames > 0 else { return url }
    buffer.frameLength = frames
    for (channel, samples) in channels.enumerated() {
      buffer.floatChannelData![channel].update(from: samples, count: samples.count)
    }
    try file.write(from: buffer)
    return url
  }
}
