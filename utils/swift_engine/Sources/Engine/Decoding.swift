// The parts of v2t/coreml.py and PieceDecoder (v2t/backends.py) that need no model, pinned to Python by golden.json.
import Foundation

/// Greedy TDT decoding over `frames` encoder frames (coreml.py's `tdt_greedy`). `predict` runs the prediction network
/// on one token and keeps its own state; `joint` scores an encoder frame against the last prediction. A duration of 0
/// stays on the frame for another token, except after a blank or `maxSymbols` tokens, where it moves on one.
public func tdtGreedy(
  frames: Int, blank: Int = 8192, maxSymbols: Int = 10,
  joint: (_ frame: Int) throws -> (token: Int, duration: Int), predict: (_ token: Int) throws -> Void
) rethrows -> [Int] {
  try predict(blank)  // the blank doubles as start-of-sequence
  var tokens: [Int] = [], frame = 0, emitted = 0
  while frame < frames {
    let (token, step) = try joint(frame)
    var duration = step
    if token != blank {
      tokens.append(token)
      try predict(token)
      emitted += 1
    }
    if duration == 0, token == blank || emitted >= maxSymbols { duration = 1 }
    if duration > 0 { emitted = 0 }
    frame += duration
  }
  return tokens
}

/// SentencePiece pieces to text: "▁" marks the start of a word.
public func detokenize(_ tokens: [Int], _ vocab: [Int: String]) -> String {
  tokens.map { vocab[$0] ?? "" }.joined().replacingOccurrences(of: "\u{2581}", with: " ")
    .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The pieces of a recording longer than one 15 s window, as ranges covering all of `samples`: cut as the iPhone app
/// cuts, but searching the Mac's 3 s around each 12 s mark, not 2.9 s.
public func pieces(_ samples: [Float]) -> [Range<Int>] {
  let cutter = PieceCutter(searchSeconds: 3)
  var ranges: [Range<Int>] = [], start = 0
  while let cut = cutter.cut(samples[start...]) {
    ranges.append(start..<start + cut)
    start += cut
  }
  if start < samples.count { ranges.append(start..<samples.count) }
  return ranges
}
