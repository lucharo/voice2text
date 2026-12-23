// Prompt-lookup decoding for cleanup, which mostly copies the dictation (v2t/backends.py's `lookup_draft` and
// `lookup_decode`), kept here because it needs no model; pinned to Python by golden.json.

/// A model answering greedily: `feed` runs tokens and returns its pick after each, `rollback` undoes the last `feed`.
public protocol LookupDecoder: AnyObject {
  var next: Int { get }  // what the prompt predicts
  func feed(_ tokens: [Int]) -> [Int]
  func checkpoint()
  func rollback(fed: Int)
}

/// The source tokens that followed the latest place the output's last `ngram` tokens occur.
func lookupDraft(_ out: [Int], _ source: [Int], draft: Int, ngram: Int) -> ArraySlice<Int> {
  guard draft > 0, out.count >= ngram, source.count >= ngram else { return [] }
  let tail = out.suffix(ngram)
  for start in stride(from: source.count - ngram, through: 0, by: -1) where source[start..<start + ngram] == tail {
    return source[(start + ngram)...].prefix(draft)
  }
  return []
}

/// Greedy decoding that checks guessed tokens from `source` in one pass; the same tokens as one at a time.
public func lookupDecode(
  _ decoder: LookupDecoder, source: [Int], eos: Set<Int>, maxTokens: Int, draft: Int = 8, ngram: Int = 3
) -> [Int] {
  var out: [Int] = [], next = decoder.next
  while !eos.contains(next), out.count < maxTokens {
    out.append(next)
    let guess = Array(lookupDraft(out, source, draft: draft, ngram: ngram))
    if guess.isEmpty {
      next = decoder.feed([next]).last!
      continue
    }
    decoder.checkpoint()
    let fed = [next] + guess, picks = decoder.feed(fed)
    var agreed = 0
    while agreed < guess.count, picks[agreed] == guess[agreed], !eos.contains(guess[agreed]) { agreed += 1 }
    out += guess.prefix(agreed)
    if agreed < guess.count {  // the model diverged: keep only what it agreed with
      decoder.rollback(fed: fed.count)
      _ = decoder.feed(Array(fed.prefix(1 + agreed)))
    }
    next = picks[agreed]
  }
  return Array(out.prefix(maxTokens))
}
