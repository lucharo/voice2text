// The parts of v2t/coreml.py that need no model, pinned to Python by golden.json.
import Foundation

/// A speech model's answer for one encoder frame: its best token, how many frames that lasts, and, from a model that
/// gives them, its likeliest tokens with their logits.
public struct SpeechStep {
  public let token: Int, duration: Int, candidates: [(token: Int, logit: Double)]
  public init(_ token: Int, _ duration: Int, candidates: [(token: Int, logit: Double)] = []) {
    (self.token, self.duration, self.candidates) = (token, duration, candidates)
  }
}

/// Greedy TDT decoding over `frames` encoder frames (coreml.py's `tdt_greedy`). `predict` runs the prediction network
/// on one token, from one state to the next; `joint` scores an encoder frame against a state. A duration of 0 stays on
/// the frame for another token, except after a blank or `maxSymbols` tokens, where it moves on one. A `favoured` term
/// that fits whole is written in place of the model's own words.
public func tdtGreedy<State>(
  frames: Int, start: State, blank: Int = 8192, maxSymbols: Int = 10, favoured: FavouredTerms? = nil,
  joint: (_ frame: Int, _ state: State) throws -> SpeechStep, predict: (_ token: Int, _ state: State) throws -> State
) rethrows -> [Int] {
  var state = try predict(blank, start)  // the blank doubles as start-of-sequence
  var tokens: [Int] = [], frame = 0, emitted = 0
  var held = -1  // the frame a term's last token stayed on: none starts there, or one could repeat
  while frame < frames {
    let step = try joint(frame, state)
    if let favoured, !step.candidates.isEmpty, frame != held,
      let term = try favoured.look(
        at: frame, of: frames, emitted: emitted, state: state, reply: step, blank: blank, maxSymbols: maxSymbols,
        joint: joint, predict: predict),
      let last = term.found.last
    {
      tokens += term.found.map(\.token)
      emitted = (last.next == frame ? emitted : 0) + term.found.count(where: { $0.frame == last.next })
      held = last.frame == last.next ? last.next : -1
      (frame, state) = (last.next, term.state)
      continue
    }
    var duration = step.duration
    if step.token != blank {
      tokens.append(step.token)
      state = try predict(step.token, state)
      emitted += 1
    }
    if duration == 0, step.token == blank || emitted >= maxSymbols { duration = 1 }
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
