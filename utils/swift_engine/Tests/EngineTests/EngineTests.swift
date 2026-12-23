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
