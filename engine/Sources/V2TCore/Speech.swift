import V2TPieces

/// A speech model, ready to use. The app and the `v2t` command know models only through this.
public protocol SpeechModel: Sendable {
  /// Where a recording is cut, so that every piece fits the model's window.
  var cutter: PieceCutter { get }
  /// The text of 16 kHz mono samples of any length; a model with a window cuts them with `cutter.ranges`.
  func transcribe(_ samples: [Float]) async throws -> String
  /// Words to prefer when the audio is close to them, as they should be written; an empty list prefers none. A model that
  /// cannot does nothing, and says so itself: a default here would win over an actor's own `favour` that is not `async`.
  func favour(_ terms: [String]) async
}

extension SpeechModel {
  /// Decodes a dictation while it is recorded: give it the audio with `add`, and everything at the end with `finish`.
  /// Once `isWanted` says no, nothing more is decoded, and `finish` throws `CancellationError`.
  public func dictation(isWanted: @escaping @Sendable () -> Bool = { true }) -> PieceTranscriber {
    // no silence added to a short last piece: that is for FluidAudio, which refuses one
    PieceTranscriber(cutter: cutter, minimumTail: 0) { samples in
      guard isWanted() else { throw CancellationError() }
      return try await transcribe(samples)
    }
  }
}

/// A piece with silence after it up to half a second: some models refuse one too short to hear.
public func padded(_ piece: ArraySlice<Float>) -> [Float] {
  piece + [Float](repeating: 0, count: max(0, 8_000 - piece.count))
}

extension PieceCutter {
  /// The Mac's cuts: 12 s pieces, each ending at the quietest moment within 3 s of its mark (v2t/coreml.py).
  public static let mac = PieceCutter(searchSeconds: 3)

  /// The pieces of a whole recording, covering all of it.
  public func ranges(in samples: [Float]) -> [Range<Int>] {
    var ranges: [Range<Int>] = [], start = 0
    while let cut = cut(samples[start...]) {
      ranges.append(start..<start + cut)
      start += cut
    }
    if start < samples.count { ranges.append(start..<samples.count) }
    return ranges
  }
}
