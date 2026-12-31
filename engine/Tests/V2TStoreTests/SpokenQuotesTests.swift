import Testing

@testable import V2TStore

/// Every text here is made up.
@Suite struct SpokenQuotesTests {
  @Test(arguments: [
    // one word, or two that belong together
    ("I tried the quote unquote quick fix", "I tried the \"quick fix\""),
    ("a quote unquote smart kettle.", "a \"smart kettle\"."),
    ("it is quote unquote finished, right?", "it is \"finished\", right?"),
    ("the quote unquote green energy tariff", "the \"green energy\" tariff"),
    ("we met the quote unquote user-friendly robot", "we met the \"user-friendly robot\""),
    ("the quote unquote family friendly film", "the \"family friendly\" film"),
    // "the" or "my" comes along, and so does a word that leans on the next
    ("on quote unquote the good days", "on \"the good days\""),
    ("it is quote unquote not included.", "it is \"not included\"."),
    ("he quote unquote signed off on it", "he \"signed off\" on it"),
    ("they quote unquote love it, but", "they \"love it\", but"),
    ("they quote unquote love it um a lot", "they \"love it\" um a lot"),
    ("he quote unquote knows best", "he \"knows best\""),
    ("she quote unquote knew when to stop", "she \"knew\" when to stop"),
    // it ends where the sentence goes on
    ("the quote unquote fix is late", "the \"fix\" is late"),
    ("the quote unquote experts say no", "the \"experts\" say no"),
    ("he quote unquote borrowed my bike", "he \"borrowed\" my bike"),
    ("they quote unquote love it a lot", "they \"love\" it a lot"),
    ("it was quote unquote repaired quickly", "it was \"repaired\" quickly"),
    ("the quote unquote fix won't last", "the \"fix\" won't last"),
    ("the quote unquote fix won’t last", "the \"fix\" won’t last"),
    ("the quote unquote fix it's called", "the \"fix\" it's called"),
    ("a quote unquote fix, tape and glue", "a \"fix\", tape and glue"),
    ("a quote unquote deal — so to speak", "a \"deal\" — so to speak"),
    ("a quote unquote quick\nfix", "a \"quick\"\nfix"),
    ("doing quote unquote hard work", "doing \"hard work\""),
    ("the bit quote unquote fixed is late", "the bit \"fixed\" is late"),
    // however the speech model or the cleanup writes it
    ("the quote-unquote quick fix", "the \"quick fix\""),
    ("the Quote, unquote, quick fix", "the \"Quick fix\""),
    ("Quote unquote progress. Then", "\"Progress\". Then"),
    ("Quote unquote iPhone sales", "\"iPhone sales\""),
    ("the \"quote unquote\" quick fix", "the \"quick fix\""),
    ("the \"quote, unquote\" quick fix", "the \"quick fix\""),
    ("the “quote unquote” quick fix", "the \"quick fix\""),
    ("the \"quote unquote quick fix\" works", "the \"quick fix\" works"),
    ("the quote unquote \"quick fix\" works", "the \"quick fix\" works"),
    ("the quote unquote um quick uh fix", "the um \"quick\" uh fix"),
    ("on quote unquote the uh good days", "on \"the uh good days\""),
    // several
    ("a quote unquote quick fix for a quote unquote small bug", "a \"quick fix\" for a \"small bug\""),
    ("quote unquote apples quote unquote oranges", "\"apples\" \"oranges\""),
    ("they quote unquote love it quote-unquote always, right", "they \"love it\" quote-unquote always, right"),
    ("the sign says quote unquote. The quote unquote quick fix", "the sign says quote unquote. The \"quick fix\""),
    ("a quote unquote \"quick fix\" for a quote unquote bug", "a \"quick fix\" for a \"bug\""),
  ]) func quotesWhatFollows(said: String, written: String) {
    #expect(UserDictionary("").apply(to: said).text == written)
    #expect(SpokenQuotes.write(written) == written, "it stays as it is the next time")
  }

  @Test(arguments: [
    ("she said quote we ship it on Monday unquote and left", "she said \"we ship it on Monday\" and left"),
    ("she said, quote, we ship it, unquote, and left", "she said, \"we ship it\", and left"),
    ("Quote we ship it. Unquote. Then she left", "\"We ship it.\" Then she left"),
    ("she said, quote. We ship it. Unquote. Then", "she said, \"We ship it.\" Then"),
    ("she said quote we ship it unquote. Then", "she said \"we ship it\". Then"),
    ("she asked quote do we ship it? unquote", "she asked \"do we ship it?\""),
    ("and I quote we ship it unquote", "and I quote, \"we ship it\""),
    ("a quote for the roof, and the quote cheap unquote tiles", "a quote for the roof, and the \"cheap\" tiles"),
    ("she said quote it is what it is unquote", "she said \"it is what it is\""),
    ("it was quote as they say unquote", "it was \"as they say\""),
    ("she said \"quote hello unquote\", then left", "she said \"hello\", then left"),
    ("she wrote \"quote hello unquote and left\"", "she wrote \"\"hello\" and left\""),
    ("she said quote \"hello\" unquote", "she said \"hello\""),
    ("she said quote I need a quote for the roof unquote", "she said \"I need a quote for the roof\""),
    ("she said that quote in my view it works unquote", "she said that \"in my view it works\""),
    ("she said quote I need a quote urgently unquote", "she said \"I need a quote urgently\""),
    ("she said quote I will quote you unquote", "she said \"I will quote you\""),
    ("she said quote now and then unquote", "she said \"now and then\""),
    ("quote , unquote. Then", "\",\". Then"),
    ("get a price quote, and the quote cheap unquote tiles", "get a price quote, and the \"cheap\" tiles"),
    ("she said quote\nthe quote cheap unquote tiles", "she said quote\nthe \"cheap\" tiles"),
    ("replace quote a unquote with quote the unquote", "replace \"a\" with \"the\""),
    ("she said \"quote hello unquote.\"", "she said \"hello.\""),
    ("she said quote hello unquote and later unquote", "she said \"hello\" and later unquote"),
    ("quote yes unquote and quote no unquote", "\"yes\" and \"no\""),
    ("the quote unquote quick fix is quote done unquote", "the \"quick fix\" is \"done\""),
  ]) func quotesWhatIsBetween(said: String, written: String) {
    #expect(SpokenQuotes.write(said) == written)
  }

  @Test(arguments: [
    // "quote" by itself
    "get a quote", "get a quote for the roof", "quote this message, then reply", "Quote.", "the quotes are in", "a misquote",
    // someone talks about the words
    "the sign says quote unquote", "the sign says quote unquote. It is wrong", "I said quote unquote and it wrote it",
    "does it handle the quote unquote correctly?", "does it handle the quote unquote correctly", "does the quote unquote work?",
    "the quote unquote is still there", "the quote unquote works now",
    "the quote unquote thing", "the words quote unquote stay", "when I say quote unquote, marks appear",
    "he wrote \"quote unquote\"", "he wrote \"quote unquote\" in the box", "he wrote \"quote unquote\" twice",
    "\"quote unquote is wrong\"", "it puts quote unquote back",
    "I say quote and then unquote", "say quote and unquote", "say quote then unquote", "say quote, the words and the unquote", "it writes quote instead of unquote", "it is called unquote", "between \"quote\" and then \"unquote\"", "write \"quote\" hello \"unquote\"",
    "a quote for the roof, unquote", "this quote is fine, unquote", "say quote one\ntwo unquote",
    "I said quote, and it waits until I say unquote", "start with quote and end by saying unquote", "quote\nwe ship it unquote",
    // nothing after it that can be quoted
    "it is quote unquote", "it is quote unquote um", "it is quote unquote the", "it is quote unquote of the best kind",
    "it is quote unquote it", "", "quote unquote",
  ]) func leavesTheWordsAlone(said: String) {
    #expect(SpokenQuotes.write(said) == said)
  }

  @Test func quotesBeforeStrictCleanup() {
    let dictionary = UserDictionary("quick fix now => hotfix\nkettle => Kettle\n")
    let twice = "quick fix now and the quote unquote quick fix now"  // marks alone would keep the second from being replaced
    #expect(dictionary.quoted(twice) == "hotfix and the \"hotfix\"")
    #expect(dictionary.quoted("the quote unquote C L I and quote unquote kettle") == "the \"CLI\" and \"kettle\"")
    #expect(UserDictionary("quote unquote => so-called").quoted("a quote unquote kettle") == "a so-called kettle")
    // replaced here, it would be replaced again after cleanup
    let growing = UserDictionary("quick fix now => hotfix, a quick fix now")
    #expect(growing.quoted("the quote unquote quick fix now") == "the quote unquote quick fix now")
  }

  @Test func quotesWhatTheDictionaryWrites() {
    let dictionary = UserDictionary("clod => Claude Code\nquick fix now => hotfix\n")
    #expect(dictionary.apply(to: "the quote unquote C L I and quote unquote clod").text == "the \"CLI\" and \"Claude Code\"")
    let (text, fired) = dictionary.apply(to: "the quote unquote quick fix now")
    #expect(text == "the \"hotfix\"" && fired == ["quick fix now => hotfix"])
    #expect(UserDictionary("quote unquote => so-called").apply(to: "the quote unquote quick fix").text == "the so-called quick fix")
  }
}
