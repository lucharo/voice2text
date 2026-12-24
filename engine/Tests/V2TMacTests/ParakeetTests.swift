import CoreML
import Testing

@testable import V2TMac

@Test func takesFramesFromAnArrayWithPaddedRows() throws {
  var padded: [Float] = [1, 2, 3, -1, 4, 5, 6, -1]  // two channels of three frames, each row padded to four
  try padded.withUnsafeMutableBytes { bytes in
    let source = try MLMultiArray(
      dataPointer: bytes.baseAddress!, shape: [1, 2, 3], dataType: .float32, strides: [8, 4, 1])
    let taken = try pick(source, frames: 1..<3)
    #expect(taken.shape == [1, 2, 2])
    #expect((0..<4).map { taken[$0].floatValue } == [2, 3, 5, 6])
    #expect(throws: EngineError.self) { try pick(source, frames: 2..<4) }
  }
}

@Test func barksLongestPieceFillsTheWindowBehindItsSilence() throws {
  let piece = [Float](repeating: 0.5, count: Parakeet.barkCutter.longestPiece)
  let sound = try Parakeet.sound(piece[...], after: Parakeet.barkLead)
  #expect(sound["audio_length"]?[0].intValue == Parakeet.window)
  let audio = try #require(sound["audio_signal"])
  #expect((0..<audio.count).map { audio[$0].floatValue } == [Float](repeating: 0, count: 4_000) + piece)
  #expect(throws: EngineError.self) { try Parakeet.sound((piece + [0.5])[...], after: Parakeet.barkLead) }
}
