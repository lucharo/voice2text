import AVFoundation
import XCTest

@testable import Engine

final class EngineTests: XCTestCase {
  func testReads16kHzFilesOnlyAndAveragesTheirChannels() throws {
    let left = (0..<16_000).map { Float($0 % 6_001 - 3_000) / 32_768 }, silent = [Float](repeating: 0, count: 16_000)
    XCTAssertEqual(try readAudio(wav([left], rate: 16_000)), left)
    XCTAssertEqual(try readAudio(wav([left, silent], rate: 16_000)), left.map { $0 / 2 })
    XCTAssertEqual(try readAudio(wav([[]], rate: 16_000)), [])
    XCTAssertThrowsError(try readAudio(wav([left], rate: 48_000)))
  }

  func testReadsA32BitFileToItsEnd() throws {
    let samples = (0..<93_680).map { Float($0 % 6_001 - 3_000) / 32_768 }
    func int(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
    func chunk(_ name: String, _ data: Data) -> Data { Data(name.utf8) + int(data.count) + data }
    // as libsndfile writes it: format 3 (float), one channel, then `fact` and `PEAK` before the samples
    let format = int(3 | 1 << 16) + int(16_000) + int(64_000) + int(4 | 32 << 16)
    let peak = int(1) + int(0) + int(0) + int(0)
    let body =
      Data("WAVE".utf8) + chunk("fmt ", format) + chunk("fact", int(samples.count)) + chunk("PEAK", peak)
      + chunk("data", samples.withUnsafeBytes { Data($0) })
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
    addTeardownBlock { try FileManager.default.removeItem(at: url) }
    try chunk("RIFF", body).write(to: url)
    let read = try readAudio(url)
    XCTAssertEqual(read.count, samples.count)
    XCTAssertTrue(read == samples)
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
