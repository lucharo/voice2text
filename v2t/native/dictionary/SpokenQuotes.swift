import Foundation

/// Quotation marks said aloud (#493): "the quote unquote quick fix" -> `the "quick fix"`, and "quote we ship it unquote"
/// around everything between the two. "quote" on its own is a word like any other. "quote unquote" does not say where
/// it ends, so the marks go around the one or two words after it that belong together, and it stays as said when
/// nothing that can be quoted follows, as when someone talks about the words themselves.
enum SpokenQuotes {
  static func write(_ text: String) -> String { quoteNext(quoteBetween(text)) }

  // MARK: "quote X unquote"

  private static let marker = try! NSRegularExpression(
    pattern: #"\n|(?<![\w'’-])(?:quote,?[ -]unquote|quote|unquote)(?![\w'’-])"#, options: .caseInsensitive)
  /// Before "quote", these make it the sentence's own verb: "and I quote we ship it unquote" keeps it.
  private static let quoters = set("i we to me")
  /// Before "quote", these say that a quotation starts, whatever "quote" comes in it.
  private static let tellers = sayers.union(set("i ask asks asked asking reply replies replied like"))
  /// After "a quote" or "the quote", these make it an ordinary word: "a quote for the roof".
  private static let nounFollowers = set("for from of on about by in at to is was and or that")
  /// What talk about the words says before "unquote", where hardly a quotation ends: "say quote and then unquote", "it
  /// closes when I say unquote".
  private static let talk = #"\b(?:(?:and|or)(?: the)?|(?<!\bnow )and then|^then|instead of|(?:when|if|once|until|then|and) \w+ sa(?:y|ys|id)|(?:and|then|by|to) say(?:ing)?)$"#

  private static func quoteBetween(_ text: String) -> String {
    let ns = text as NSString
    var out = "", done = 0, quotes: [NSRange] = []
    for match in marker.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      switch ns.substring(with: match.range).lowercased() {
      case "quote": quotes.append(match.range)
      case "\n": quotes = []
      case "unquote":
        defer { quotes = [] }
        guard let opener = opener(among: quotes, in: ns) else { continue }
        let start = opener.location + opener.length, end = match.range.location + match.range.length
        let between = ns.substring(with: NSRange(location: start, length: match.range.location - start))
        guard between.range(of: #"^[.,:]?[ \t]+\S.*[ \t]$"#, options: .regularExpression) != nil,
          words(between).joined(separator: " ").range(of: talk, options: .regularExpression) == nil else { continue }
        var said = between.replacingOccurrences(of: #"^[.,:]?[ \t]+|(?<=\S),?[ \t]+$"#, with: "", options: .regularExpression)
        let before = ns.substring(to: opener.location), after = ns.substring(from: end), hasStop = after.first == "."
        // by the speech model, around it all or around what is quoted
        let isMarked = isMark(before.last) && isMark((hasStop ? after.dropFirst() : after[...]).first) || isMark(said.first) && isMark(said.last)
        var quote = ns.substring(with: opener)
        if quoters.contains(words(before).last ?? "") {
          quote += ", "
        } else {
          if quote.first == "Q" { said = capitalised(said) }
          quote = ""
        }
        out += ns.substring(with: NSRange(location: done, length: opener.location - done)) + quote + (isMarked ? said : "\"\(said)\"")
        // one full stop where the quotation has its own
        done = end + (hasStop && said.last.map(".?!".contains) == true ? 1 : 0)
      default: continue  // "quote unquote" is for `quoteNext`
      }
    }
    return out + ns.substring(from: done)
  }

  /// The "quote" that opens what "unquote" closes: the one after a word such as "said", whatever "quote" comes later
  /// ("she said quote I need a quote today unquote"), else the last, unless that is an ordinary word.
  private static func opener(among quotes: [NSRange], in text: NSString) -> NSRange? {
    func before(_ quote: NSRange) -> String { words(text.substring(to: quote.location)).last ?? "" }
    if let told = quotes.last(where: { tellers.contains(before($0)) }) { return told }
    guard let last = quotes.last, kind(before(last)) == .article || before(last) == "this" else { return quotes.last }
    let next = words(text.substring(from: last.location + last.length)).first ?? ""
    return nounFollowers.contains(next) ? nil : last
  }

  // MARK: "quote unquote X"

  // The speech model may write its own marks around the two words, or a comma after them. What follows ends where the
  // next "quote unquote" starts.
  private static let next = try! NSRegularExpression(pattern:
    #"(?<![\w'’-])(?:(["“])quote,?[ -]unquote["”]|(quote),?[ -]unquote)(,?)[ \t]+((?:(?!\bquote,?[ -]unquote\b)[^\n])+)"#, options: .caseInsensitive)
  private static let token = try! NSRegularExpression(pattern: #"[^\s—]+|—"#)

  /// The most words quoted, past "the" or "my".
  private static let most = 2
  private static let sayers = set("say says said saying write writes wrote written writing type types typed typing hear hears heard")
  /// What someone calls the two words, before them ("the words quote unquote") and after "the", where "work" is asked of
  /// them as well ("does the quote unquote work").
  private static let names = set("word words phrase expression")
  private static let namesAfter = names.union(set("thing bit part marks work"))

  private enum Kind {
    /// Can be quoted: any word not listed below, and "quickly" when nothing comes before it.
    case content, manner
    /// Comes along with a word that can.
    case article, adverb, particle
    /// Ends the quotation, as a sentence goes on there: "the quote unquote experts say".
    case verb, object, joining, filler
  }
  private static let kinds: [(Kind, Set<String>)] = [
    (.filler, set("um uh er erm ah hmm mm")),
    (.article, set("the a an my your his her our their its")),
    (.adverb, set("""
      just not no very really too so more most less even only also still already yet now then again here there today \
      tomorrow yesterday right well maybe perhaps anyway instead either never always ahead together last next ago
      """)),
    (.particle, set("up out off down away back")),
    (.object, set("it me us him them")),
    (.verb, set("""
      say says said think thinks thought know knows knew want wants wanted mean means meant make makes made go goes went \
      come comes came get gets got take takes took give gives gave tell tells told seem seems seemed look looks looked \
      keep keeps kept works worked happen happens happened become becomes became
      """)),
    (.joining, set("""
      i you he she we they who whom whose which what whatever that this these those everything everyone everybody \
      everywhere something someone somebody anything anyone anybody nothing nobody all both each every some any and or \
      but nor because if when whenever while where wherever whereas although though unless until than as how why of to \
      in into on onto at by for from with within without about over under after before between through during against \
      across around near per via like is are was were be been being am has have had do does did will would can could \
      cannot should shall may might must gonna yeah yes okay ok
      """)),
  ]

  private static let notManner = set("friendly family reply supply assembly anomaly daily weekly monthly early likely fly")

  private static func kind(_ word: String) -> Kind {
    if let known = kinds.first(where: { $0.1.contains(word) }) { return known.0 }
    // "it's", "we'll", "don't", but not "agent's"
    let stem = word.prefix { $0 != "'" }
    if word.hasSuffix("n't") || stem != word && [.joining, .object].contains(kind(String(stem))) { return .joining }
    return word.hasSuffix("ly") && !notManner.contains(word) ? .manner : .content
  }

  private static func quoteNext(_ text: String) -> String {
    var out = text, from = 0
    while let match = next.firstMatch(in: out, range: NSRange(location: from, length: (out as NSString).length - from)) {
      let ns = out as NSString, before = ns.substring(to: match.range.location), last = words(before).last ?? ""
      func group(_ n: Int) -> String { match.range(at: n).length > 0 ? ns.substring(with: match.range(at: n)) : "" }
      let rest = group(4), begins = match.range(at: 4).location
      // "when I say quote unquote, it" and "the words quote unquote" mean the words
      let isMeant = names.contains(last) || sayers.contains(last) && !(group(1) + group(3)).isEmpty
      let isMarked = isMark(rest.first)  // by the cleanup model
      guard !isMeant, let found = isMarked ? 0..<0 : quotation(in: rest, afterArticle: kind(last) == .article) else {
        from = begins
        continue
      }
      var said = ns.substring(with: NSRange(location: begins + found.lowerBound, length: found.count))
      if group(2).first == "Q" { said = capitalised(said) }
      if !isMarked, !isMark(before.last) { said = "\"\(said)\"" }
      let written = before + (rest as NSString).substring(to: found.lowerBound) + said
      out = written + ns.substring(from: begins + found.upperBound)
      from = (written as NSString).length
    }
    return out
  }

  /// The part of what follows "quote unquote" to quote, nil when there is none.
  private static func quotation(in rest: String, afterArticle: Bool) -> Range<Int>? {
    let ns = rest as NSString
    let tokens = token.matches(in: rest, range: NSRange(location: 0, length: ns.length)).map { match in
      let whole = ns.substring(with: match.range)
      let bare = whole.replacingOccurrences(of: #"[.,;:?!…)\]}"”—]+$"#, with: "", options: .regularExpression)
      let word = bare.lowercased().replacingOccurrences(of: "’", with: "'"), start = match.range.location
      return (word: word, kind: kind(word), range: start..<start + (bare as NSString).length, endsClause: bare != whole)
    }
    var start: Int?, end = 0, count = 0, isFound = false
    for (n, (word, kind, range, endsClause)) in tokens.enumerated() {
      if word.isEmpty { break }
      let isLast = endsClause || n + 1 == tokens.count || tokens[n + 1].kind == .filler
      if isFound {
        guard kind == .content || kind == .particle || kind == .object && isLast else { break }
      } else {
        if kind == .filler, start == nil { continue }  // it stays before the marks
        if kind == .joining || kind == .object { return nil }
        // "the quote unquote works", "handle the quote unquote correctly": the words themselves
        if afterArticle, start == nil, kind == .verb || namesAfter.contains(word) || kind == .manner && isLast { return nil }
        isFound = kind == .content || kind == .manner || kind == .verb
      }
      start = start ?? range.lowerBound
      end = range.upperBound
      if kind != .article, kind != .filler { count += 1 }
      if endsClause || count == most || kind == .object { break }
    }
    return isFound ? start.map { $0..<end } : nil
  }

  // MARK: words

  private static func isMark(_ character: Character?) -> Bool { character.map { "\"“”".contains($0) } == true }

  private static func set(_ words: String) -> Set<String> { Set(words.split(separator: " ").map(String.init)) }

  private static func words(_ text: String) -> [String] {
    text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" && $0 != "-" }.map(String.init)
  }

  /// With its first letter a capital, where "Quote" had one; a word with capitals of its own ("iPhone") stays.
  private static func capitalised(_ said: String) -> String {
    guard let first = said.firstIndex(where: \.isLetter),
      !said[first...].prefix(while: { !$0.isWhitespace }).contains(where: \.isUppercase) else { return said }
    return said.replacingCharacters(in: first...first, with: said[first].uppercased())
  }
}
