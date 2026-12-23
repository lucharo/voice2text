import AVFoundation
import CoreML
import XCTest

@testable import Engine

final class EngineTests: XCTestCase {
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
