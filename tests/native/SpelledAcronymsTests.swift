import Foundation

// The iPhone's port of the Mac engine's spelled-acronym joining (v2t/native/dictionary/SpelledAcronyms.swift),
// checked against the cases of 0.9.1's own tests (test_join_spelled_acronyms and
// test_a_spelled_replacement_matches_spaced_lowercase_and_dotted_text), so that it stays as it was.
// Built and run by tests/native/run.zsh.

@main struct SpelledAcronymsTests {
  static func main() {
    var failures = 0
    func expect(_ got: String, _ want: String, _ input: String) {
      if got != want {
        failures += 1
        print("FAIL \(input.debugDescription): got \(got.debugDescription), want \(want.debugDescription)")
      }
    }

    let joins: [(String, String)] = [
      // spaces, dots, hyphens, dot and space; two letters are enough
      ("try the C L I now", "try the CLI now"),
      ("an F.A.Q page", "an FAQ page"),
      ("the C-L-I flags", "the CLI flags"),
      ("ask the A. I. agent", "ask the AI agent"),
      ("a D B table", "a DB table"),
      ("all the F A Qs", "all the FAQs"),
      // a dotted acronym's last full stop stays only where a sentence can end
      ("the U.S. office", "the US office"),
      ("update the F.A.Q. Then ship", "update the F.A.Q. Then ship"),
      ("the U.S. Congress", "the U.S. Congress"),
      ("read the F.A.Q. 10 examples follow", "read the F.A.Q. 10 examples follow"),
      ("in the U. K. I've lived", "in the U. K. I've lived"),
      ("the U.K., for one", "the UK, for one"),
      ("open the F.A.Q.", "open the FAQ."),
      ("the U.V., for example", "the UV, for example"),
      // a space-separated run keeps the sentence's full stop
      ("from within B B. Next", "from within BB. Next"),
      // left alone: stutters, a clause's I, a sentence ending, single letters
      ("I I think so", "I I think so"),
      ("open the C L I I think", "open the CLI I think"),
      ("open the C L I I can use", "open the CLI I can use"),
      ("what does the C L I do?", "what does the CLI do?"),
      ("the F A Qs I wrote", "the FAQs I wrote"),
      ("the F A Qs' answers", "the FAQs' answers"),
      ("I S S H into the server", "I SSH into the server"),
      ("so I B M said no", "so IBM said no"),
      ("call the A. P. I endpoint", "call the A. P. I endpoint"),
      ("I chose option B. C was down", "I chose option B. C was down"),
      ("open the F.A.Q. I think", "open the FAQ. I think"),
      ("open the F.A.Q.\n", "open the FAQ.\n"),
      ("he said \"see the F.A.Q.\"", "he said \"see the FAQ.\""),
      ("the C L I and the agent", "the CLI and the agent"),
      ("go with option B. I think so", "go with option B. I think so"),
      ("plan B is fine", "plan B is fine"),
      ("the C L I's flags", "the CLI's flags"),
      ("the C L I'm using", "the C L I'm using"),
      ("a C L I-based tool", "a C L I-based tool"),
      ("Mr T and Mr B", "Mr T and Mr B"),
      // more, each as v2t/config.py's join_spelled_acronyms gives it (30 Nov 2026)
      ("so the C L I think works", "so the CL I think works"),
      ("the A B I remember", "the AB I remember"),
      ("the U.S.A. was", "the USA was"),
      ("A. B. C. D.", "ABCD."),
      ("e.g. the R N A seq", "e.g. the RNA seq"),
    ]
    for (text, want) in joins { expect(SpelledAcronyms.join(text), want, text) }

    // the whole of it, through the iPhone's own dictionary, as DictationService runs it
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-acronym-tests-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("dictionary.txt")
    try! "A B testing => A/B testing\nU.S. => United States\nf a q page => help page\nI B M => IBM Corp\n"
      .write(to: file, atomically: true, encoding: .utf8)
    let dictionary = PersonalDictionary(file: file, writer: "app")
    let replaced: [(String, String)] = [
      ("we ran a b testing", "we ran A/B testing"),
      ("in the US office", "in the United States office"),
      ("in the U.S. office", "in the United States office"),
      ("see the F A Q page", "see the help page"),
      ("so I B M said no", "so IBM Corp said no"),
      ("the quote unquote F A Q", "the \"FAQ\""),  // quotation marks said aloud (SpokenQuotesTests.swift in engine/)
    ]
    for (text, want) in replaced { expect(dictionary.apply(to: text), want, text) }

    let total = joins.count + replaced.count
    print(failures == 0 ? "all \(total) acronym cases passed" : "\(failures) of \(total) acronym cases failed")
    exit(failures == 0 ? 0 : 1)
  }
}
