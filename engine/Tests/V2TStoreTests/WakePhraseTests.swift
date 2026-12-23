import Testing

@testable import V2TStore

@Test func findsAndRemovesTheWakePhraseAsPythonDoes() {
  for case_ in Golden.shared.wake_phrases {
    for text in case_.texts {
      let name: Comment = "\(case_.phrase): \(text.text)"
      #expect(WakePhrase.opens(text.text, with: case_.phrase) == text.opens, name)
      #expect(Array(WakePhrase.remove(case_.phrase, from: text.text).utf8) == Array(text.rest.utf8), name)
    }
  }
}

/// Where Python takes a letter too many.
@Test func removesNoMoreThanAPhraseWhoseLettersGrowInLowerCase() {
  #expect(WakePhrase.remove("İ你好", from: "İ你好买奶") == "买奶")
}

@Test func findsSpeechInARoomAsPythonDoes() {
  for (n, sound) in Golden.shared.sounds.enumerated() {
    var finder = SpeechFinder(), found: [SpeechFinder.Speech] = []
    for part in sound.parts {
      let samples = (0..<Int((part.seconds * 16_000).rounded())).map { $0 % 2 == 0 ? part.loud : -part.loud }
      if part.on == "key pressed" { finder.restart() }
      if part.on == "phrase", let last = found.last { finder.settle(at: last.floor) }
      for start in stride(from: 0, to: samples.count, by: sound.block) {
        found += finder.hear(
          Array(samples[start..<min(start + sound.block, samples.count)]), isResting: part.on == "dictation",
          isInCall: { part.on == "call" })
      }
    }
    #expect(found.map(\.range) == sound.found.map { $0.from..<$0.to }, "sound \(n)")
    #expect(zip(found, sound.found).allSatisfy { abs($0.floor - $1.floor) < 1e-4 }, "sound \(n)")
  }
}
