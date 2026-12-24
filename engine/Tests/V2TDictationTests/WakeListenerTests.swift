import Foundation
import Testing
import V2TCore

@testable import V2TDictation
@testable import V2TStore

/// Somebody at a Mac that listens for "dictate".
extension Desk {
  fileprivate func quiet(_ seconds: Int) -> [Float] { [Float](repeating: 0.001, count: seconds * 16_000) }
  fileprivate func say(_ sentences: ClosedRange<Int>) { ownMicrophone.send(speech(sentences)) }
  fileprivate func pause(_ seconds: Int = 1) { ownMicrophone.send(quiet(seconds)) }
  fileprivate func sayPhrase() {
    say(wakePhrase...wakePhrase)
    pause()
  }
  /// Until the pill shows `words`. The room goes on meanwhile, louder than silence, as the words come with the next sound.
  fileprivate func shows(_ words: String) async throws {
    try await eventually("it shows \(words)") {
      ownMicrophone.send([Float](repeating: 0.03, count: 1600))
      return status["partial"].map { "\($0)".contains(words) } == true
    }
  }
  /// Until it has taken what was said so far.
  fileprivate func listens() { _ = recorder.wake.floor }

  fileprivate func listen(_ isOn: Bool = true, for phrase: String? = nil, untilSilentFor seconds: Int = 3) {
    var settings = Settings()
    settings.wakeSilenceSeconds = seconds
    if let phrase { (settings.wakePhrase, settings.mode) = (phrase, "strict") }
    (settings.wakeEnabled, settings.liveTranscript) = (isOn, true)
    use(equipment(settings))
  }
  fileprivate func isListening() async throws { try await eventually("it listens") { status["wake"] == "listening" } }
}

private func withListener(_ body: (Desk) async throws -> Void) async throws {
  try await withDesk { desk in
    desk.listen()
    try await desk.isListening()
    desk.pause()
    try await body(desk)
  }
}

@Suite struct WakeListenerTests {
  @Test func thePhraseStartsADictationThatSilenceEnds() async throws {
    try await withListener { desk in
      await desk.speechGate.close()
      desk.sayPhrase()
      try await eventually("it is written down") { await desk.listener.asked == 1 }
      desk.say(60...62)  // said before the phrase is recognised, and louder
      await desk.speechGate.open()
      try await desk.reaches("recording")
      #expect(desk.status["hands_free"] == true)
      desk.say(1...20)
      try await desk.shows("sentence 20 ")
      desk.pause(2)  // of the three that end it
      desk.say(21...21)
      desk.pause(3)
      try await desk.reaches("idle")

      let said = "\(text(60...62)) \(text(1...21))"
      try desk.expect([
        "trigger": "wake", "device": "MacBook Pro Microphone", "raw": .text(said), "outcome": "pasted", "streamed": true,
      ])
      #expect(desk.mac.pasted == [said.replacingOccurrences(of: "so", with: "So")])
      #expect(await desk.cleaner.asked.joined(separator: " ") == said, "some of it cleaned while it was said, none twice")
      #expect(await desk.cleaner.asked.count > 1)
      #expect(desk.microphone.openAfterStops == [], "the other microphone was never opened")

      desk.sayPhrase()  // softer than what was said last
      try await desk.reaches("recording")
      desk.pause(3)
      try await desk.reaches("idle")
      #expect(try desk.rows().count == 1 && desk.mac.pasted.count == 1, "it was the phrase and nothing else")
    }
  }

  @Test(arguments: ["a tap on the hotkey", "five seconds", "a call"])
  func startsNothingOnceSomethingHasComeBetween(what: String) async throws {
    try await withListener { desk in
      await desk.speechGate.close()
      desk.sayPhrase()
      try await eventually("it is written down") { await desk.listener.asked == 1 }
      let checks = desk.mac.callChecks
      switch what {
      case "a call": desk.mac.call(true)
      case "five seconds": desk.pause(5)
      default:
        desk.hand.tap()
        try await eventually("the tap is over") { !desk.microphone.openAfterStops.isEmpty }
      }
      desk.listens()
      await desk.speechGate.open()
      if what == "a call" {
        try await eventually("it asks") { desk.mac.callChecks > checks }
      } else {
        desk.say(1...1)
        desk.pause()
        try await eventually("the next is written down") { await desk.listener.answered == 2 }
      }
      desk.listens()
      try await desk.dictate(speech(2...2))
      try await desk.reaches("idle")
      try desk.expect(["trigger": "hold", "device": "Studio Display", "raw": .text(sentence(2))])
    }
  }

  @Test(arguments: [true, false])
  func aModelStillLoadingIsNotGivenWhatIsNoLongerThePhrase(aDictationCame: Bool) async throws {
    try await withDesk { desk in
      let loaded = Gate()
      var settings = Settings()
      (settings.wakeEnabled, settings.liveTranscript) = (true, false)
      desk.use(
        desk.equipment(
          settings,
          speech: Task { [listener = desk.listener] in
            await loaded.pass()
            return listener
          }))
      try await desk.isListening()
      desk.pause()
      desk.sayPhrase()
      if aDictationCame {
        desk.listens()
        try await desk.dictate(speech(1...1))
        try await desk.reaches("loading-stt")
      } else {
        desk.pause(5)
        desk.listens()
      }
      await loaded.open()
      try await desk.reaches("idle")
      desk.sayPhrase()
      try await desk.reaches("recording")
      #expect(await desk.listener.asked == (aDictationCame ? 2 : 1), "the dictation and the second phrase")
      desk.pause(3)
      try await desk.reaches("idle")
    }
  }

  @Test func hearsNoPhraseInACallADictationOrASentence() async throws {
    try await withListener { desk in
      desk.mac.call(true)
      desk.sayPhrase()
      desk.listens()
      desk.mac.call(false)
      desk.pause()
      try await desk.hold()
      desk.sayPhrase()
      desk.listens()
      desk.hand.escape()
      try await desk.reaches("cancelled")
      #expect(await desk.listener.asked == 0)

      desk.ownMicrophone.send(speech(1...1) + speech(wakePhrase...wakePhrase))
      desk.pause()
      try await eventually("it is written down") { await desk.listener.answered == 1 }
      desk.sayPhrase()
      try await desk.reaches("recording")
      desk.say(2...2)
      desk.pause(3)
      try await desk.reaches("idle")
      try desk.expect(["trigger": "wake", "raw": .text(sentence(2))])
    }
  }

  @Test func undoGoesOnListeningWhereItWas() async throws {
    try await withListener { desk in
      desk.sayPhrase()
      try await desk.reaches("recording")
      desk.say(1...1)
      try await desk.shows("sentence 1 ")
      #expect(desk.status["partial"] == .text(sentence(1)), "its words, not the phrase")
      desk.hand.escape()
      try await desk.reaches("cancelled")
      #expect(desk.microphone.openAfterStops == [], "that is another's")
      desk.hand.undo()
      try await desk.reaches("recording")
      desk.say(2...2)
      desk.pause(3)
      try await desk.reaches("idle")
      try desk.expect(["trigger": "wake", "device": "MacBook Pro Microphone", "raw": .text(text(1...2))])
    }
  }

  @Test func turnedOffItStopsOnceTheDictationIsOver() async throws {
    try await withListener { desk in
      desk.sayPhrase()
      try await desk.reaches("recording")
      desk.listen(false)
      desk.say(1...1)
      desk.listens()
      #expect(desk.ownMicrophone.isOpen)
      desk.hand.tap()
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(sentence(1))])
      try await eventually("it has stopped") { !desk.ownMicrophone.isOpen && desk.status["wake"] == nil }
    }
  }

  @Test func hearsANewPhraseOnlyInWhatIsSaidFromThenOn() async throws {
    try await withListener { desk in
      await desk.speechGate.close()
      desk.say(1...1)
      desk.pause()
      try await eventually("it is written down") { await desk.listener.asked == 1 }
      desk.listen(for: "so this is")
      try await eventually("the settings are in use") { desk.status["mode"] == "strict" }
      desk.listens()
      await desk.speechGate.open()
      try await eventually("it has been") { await desk.listener.answered == 1 }
      desk.say(2...2)
      desk.pause()
      try await desk.reaches("recording")
      desk.say(3...3)
      desk.pause(3)
      try await desk.reaches("idle")
      try desk.expect(["trigger": "wake", "raw": .text("sentence 2 of all the ones said. \(sentence(3))")])
    }
  }

  @Test(arguments: [true, false])
  func endsADictationWhoseMicrophoneHasGone(isStillOn: Bool) async throws {
    try await withListener { desk in
      desk.sayPhrase()
      try await desk.reaches("recording")
      desk.say(1...1)
      if !isStillOn {
        desk.listen(false, for: "dictate")
        try await eventually("the settings are in use") { desk.status["mode"] == "strict" }
      }
      desk.listens()
      desk.ownMicrophone.fail("This Mac has no microphone of its own")
      desk.recorder.wake.keepOn(at: WakeListener.now + 11)
      try await desk.reaches("idle")
      try desk.expect(["trigger": "wake", "raw": .text(sentence(1))])

      desk.ownMicrophone.fail(nil)
      desk.recorder.wake.keepOn(at: WakeListener.now + 11)
      try await eventually("it goes on as it is set") { desk.status["wake"] == (isStillOn ? "listening" : nil) }
    }
  }

  @Test func leavesOutThePhraseItHeardWhateverItIsNow() async throws {
    try await withListener { desk in
      let send = desk.hand.send
      desk.hand.send = { command in
        if case .wake = command { desk.listen(for: "so this is") }
        send(command)
      }
      desk.sayPhrase()
      try await desk.reaches("recording")
      desk.say(1...1)
      desk.pause(3)
      try await desk.reaches("idle")
      #expect(desk.status["mode"] == "strict")
      try desk.expect(["trigger": "wake", "raw": .text(sentence(1))])
    }
  }

  @Test(arguments: [3, 20])
  func aDictationGoesOnWithTheMicrophoneThatReplacesItsOwn(silence: Int) async throws {
    try await withDesk { desk in
      desk.listen(untilSilentFor: silence)
      try await desk.isListening()
      desk.pause()
      desk.sayPhrase()
      try await desk.reaches("recording")
      desk.say(1...1)
      desk.listens()
      desk.ownMicrophone.become("Studio Display Microphone")
      desk.recorder.wake.keepOn(at: WakeListener.now + 11)
      if silence > 10 {
        try await eventually("it says so") { desk.status["notice"] == "Switched to Studio Display Microphone" }
        desk.say(2...2)
        desk.listens()
        desk.hand.tap()
      }
      try await desk.reaches("idle")
      try desk.expect([
        "device": "MacBook Pro Microphone", "input_switched_to": silence > 10 ? "Studio Display Microphone" : nil,
        "raw": .text(text(1...(silence > 10 ? 2 : 1))),
      ])
    }
  }

  @Test func saysWhereItCannotListenAndTriesAgain() async throws {
    try await withDesk { desk in
      desk.ownMicrophone.fail("This Mac has no microphone of its own")
      desk.listen()
      try await eventually("it says so") { desk.status["wake"] == "unavailable" }
      try await desk.dictate(speech(1...1))
      try await desk.reaches("idle")
      #expect(desk.mac.pasted.count == 1)

      desk.ownMicrophone.fail(nil)
      desk.recorder.wake.keepOn(at: WakeListener.now + 11)
      try await desk.isListening()
      desk.recorder.wake.keepOn(at: WakeListener.now + 5)
      desk.listens()
      #expect(desk.ownMicrophone.openAfterStops == [])
      desk.recorder.wake.keepOn(at: WakeListener.now + 11)  // not a sound from it for so long
      desk.listens()
      #expect(desk.ownMicrophone.openAfterStops == [0] && desk.ownMicrophone.isOpen)
    }
  }
}
