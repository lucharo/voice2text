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
