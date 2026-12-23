// v2t/term_bias.py, which holds the reasons and the measurements behind its limits; pinned to it by golden.json.
import Foundation

/// The dictionary's words, favoured while the speech model decodes: from any step where a term could start, the cheapest
/// way to spell the whole term is written in place of the model's own words when it gives up at most `limit` logits.
/// Not safe to share between threads: it remembers what it worked out.
public final class FavouredTerms {
  typealias Text = [Unicode.Scalar]
  typealias Found = (token: Int, frame: Int, next: Int)

  static let budget = 60  // model steps one search may take
  private static let mark: Unicode.Scalar = "\u{2581}"  // a word's start in a piece

  let limit: Double
  private let text: [Int: Text]
  private let ids: [Text: [Int]]
  private let terms: Set<Text>
  private let unfinished: [Text: [Text]]  // each start of a term, and the terms it starts
  private var following: [Text: [Int: Text]] = [:]

  /// Nil when no term has the three letters it takes to stand out from ordinary speech.
  public init?(_ terms: [String], vocab: [Int: String], limit: Double = 4.5) {
    self.limit = limit
    self.terms = Set(terms.filter { $0.unicodeScalars.count(where: { $0 == "_" || Self.isAlphanumeric($0) }) >= 3 }.map(Self.pieces))
    if self.terms.isEmpty { return nil }
    text = vocab.filter { !($0.value.hasPrefix("<") && $0.value.hasSuffix(">")) }
      .mapValues { Self.fold($0).map { $0 == " " ? Self.mark : $0 } }
    ids = Dictionary(grouping: text.keys.sorted()) { [text] in text[$0]! }
    var unfinished: [Text: [Text]] = [:]
    for term in self.terms {
      for end in term.indices { unfinished[Array(term[..<end]), default: []].append(term) }
    }
    self.unfinished = unfinished
  }

  /// The cheapest whole term starting at `frame`, and the decoder's state after it. `reply` is the model's answer there,
  /// which the caller already has.
  func look<State>(
    at frame: Int, of frames: Int, emitted: Int, state: State, reply: SpeechStep, blank: Int, maxSymbols: Int,
    joint: (_ frame: Int, _ state: State) throws -> SpeechStep, predict: (_ token: Int, _ state: State) throws -> State
  ) rethrows -> (found: [Found], state: State)? {
    var paths = [Path<State>(cost: 0, text: [], frame: frame, emitted: emitted, state: state, found: [])]
    for _ in 0..<Self.budget {
      // the cheapest, and of equals the one found first: `min` keeps the earliest, and paths are kept in order
      guard let cheapest = paths.indices.min(by: { paths[$0].cost < paths[$1].cost }) else { return nil }
      let path = paths.remove(at: cheapest), whole = terms.contains(path.text)
      if path.frame >= frames {
        if whole { return (path.found, path.state) }
        continue
      }
      let step = path.text.isEmpty ? reply : try joint(path.frame, path.state)
      if whole, step.token != blank, endsWord(before: step.token) { return (path.found, path.state) }
      if !path.text.isEmpty, step.token == blank {
        var waiting = path
        waiting.frame += max(1, step.duration)
        waiting.emitted = 0
        paths.append(waiting)
      }
      let nexts = continuations(of: path.text), top = step.candidates.map(\.logit).max() ?? 0
      for (token, logit) in step.candidates {
        let cost = path.cost + top - logit
        guard let text = nexts[token], cost <= limit else { continue }
        let ahead = step.duration == 0 && path.emitted + 1 >= maxSymbols ? 1 : step.duration
        paths.append(
          Path(
            cost: cost, text: text, frame: path.frame + ahead, emitted: ahead > 0 ? 0 : path.emitted + 1,
            state: try predict(token, path.state), found: path.found + [(token, path.frame, path.frame + ahead)]))
      }
    }
    return nil
  }

  /// Every token that takes `done` nearer a term, and the text with it.
  private func continuations(of done: Text) -> [Int: Text] {
    if let known = following[done] { return known }
    var nexts: [Int: Text] = [:]
    for term in unfinished[done] ?? [] {
      for end in done.count + 1..<term.count + 1 {
        let piece = Array(term[done.count..<end])
        if piece != [Self.mark] { for id in ids[piece] ?? [] { nexts[id] = Array(term[..<end]) } }
      }
    }
    following[done] = nexts
    return nexts
  }

  private func endsWord(before token: Int) -> Bool { !(text[token]?.first.map(Self.isAlphanumeric) ?? false) }

  /// "Steve Jobs" to "▁steve▁jobs", as the model's pieces spell it.
  private static func pieces(_ term: String) -> Text {
    fold(term).split { $0.properties.isWhitespace }.flatMap { [mark] + $0 }
  }

  private static func fold(_ text: String) -> Text {
    Array(text.lowercased().precomposedStringWithCanonicalMapping.unicodeScalars)
  }

  private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
    default: scalar.properties.numericType != nil
    }
  }
}

/// A term spelled so far, and the decoder where that leaves it.
private struct Path<State> {
  var cost: Double, text: FavouredTerms.Text, frame: Int, emitted: Int, state: State, found: [FavouredTerms.Found]
}
