import Foundation
import Testing
import V2TCore

@testable import V2TDictation
@testable import V2TStore

@Suite struct RecorderTests {
  @Test func writesCleansAndPastesWhatWasSaidWhileTheKeyWasHeld() async throws {
    try await withDesk { desk in
      try "Qwen\nsentence 1 => sentence one\n".write(to: desk.folder.dictionary, atomically: true, encoding: .utf8)
      try await desk.reaches("idle")
      try await desk.dictate(speech(1...2))
      try await desk.reaches("idle")
      let pasted = "So this is sentence one of all the ones said. So this is sentence 2 of all the ones said."
      #expect(desk.mac.pasted == [pasted])
      try desk.expect([
        "trigger": "hold", "device": "Studio Display", "input_switched_to": nil, "sample_rate": 16_000, "audio_s": 2.4,
        "backend": "parakeet-coreml", "model": "parakeet-v3", "streamed": false, "raw": .text(text(1...2)), "clean": .text(pasted),
        "app": "Notes", "mode": "casual", "processing_mode": "cleanup", "cleanup_engine": "mlx", "cleanup_model": "qwen",
        "cleanup_chunks": 1, "cleanup_guarded": 0, "cleanup_limited": 0, "replacements": 1, "peak": 0.12, "outcome": "pasted",
      ])
      let row = try desk.rows()[0]
      for name in ["ts", "stt_s", "cleanup_s", "paste_s"] { #expect(row[name] != nil, "\(name)") }
      guard case .int(let id)? = row["id"] else { throw Failed(description: "no id") }
      let kept = Recordings(in: desk.folder).all().map(\.lastPathComponent)
      #expect(kept.count == 1 && kept[0].hasSuffix("-\(id).wav"))
      #expect(await desk.listener.favoured == ["Qwen", "sentence one"])
      #expect(await desk.cleaner.vocabulary == ["Qwen"])
      #expect(desk.microphone.openAfterStops == [0] && desk.mac.events == ["resume music"])
      #expect(desk.status["stt"] == "Parakeet v3" && desk.status["cleanup"] == "Qwen3.5" && desk.status["error"] == "")
    }
  }

  @Test(arguments: [
    // cleanup, what the model is given, what is pasted
    (nil, nil, "so this is the \"quick fix\"."),
    ("casual", "so this is the quote unquote quick fix.", "So this is the \"quick fix\"."),
    ("strict", "so this is the \"quick fix\".", "So this is the \"quick fix\"."),
  ] as [(String?, String?, String)]) func writesQuotationMarksSaidAloud(mode: String?, given: String?, pasted: String) async throws {
    try await withDesk { desk in
      var settings = Settings()
      settings.cleanupEnabled = mode != nil
      if let mode { settings.mode = mode }
      desk.use(desk.equipment(settings))
      try await desk.reaches("idle")
      try await desk.dictate(speech(quoting...quoting))
      try await desk.reaches("idle")
      #expect(desk.mac.pasted == [pasted])
      #expect(await desk.cleaner.asked == [given].compactMap { $0 })
      try desk.expect(["raw": .text(sentence(quoting)), "clean": .text(pasted)])
    }
  }

  @Test func strictCleanupGetsALongQuotationWhole() async throws {
    try await withDesk { desk in
      var settings = Settings()
      settings.mode = "strict"
      desk.use(desk.equipment(settings))
      try await desk.reaches("idle")
      try await desk.hold()
      desk.microphone.send(speech(opening...opening) + speech(1...21))
      try await eventually("the words so far") { desk.status["words"] != nil }
      desk.microphone.send(speech(closing...closing))
      desk.hand.release()
      try await desk.reaches("idle")
      let given = "so she said \"it goes on. \(text(1...21)) it ends here\"."
      #expect(await desk.cleaner.asked.joined(separator: " ") == given)
      #expect(desk.mac.pasted == [given.replacingOccurrences(of: "so this", with: "So this")])
      try desk.expect(["streamed": true])
    }
  }

  @Test func writesAndCleansALongOneWhileItIsSaid() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send(speech(1...21))
      try await eventually("the words so far") { desk.status["words"] != nil }
      let status = desk.status
      #expect(status["state"] == "recording" && status["hands_free"] == false)
      guard case .text(let partial)? = status["partial"] else { throw Failed(description: "no partial") }
      #expect(partial.count <= 80 && text(1...21).contains(" \(partial)"), "\(partial)")
      try await eventually("some of it is clean") { await !desk.cleaner.asked.isEmpty }

      desk.microphone.send(speech(22...23))
      desk.hand.release()
      try await desk.reaches("idle")
      #expect(desk.mac.pasted == [text(1...23).replacingOccurrences(of: "so", with: "So")])
      let asked = await desk.cleaner.asked
      #expect(asked.joined(separator: " ") == text(1...23), "nothing is cleaned twice")
      // two pieces of eight sentences; the one that ends a piece may yet go on
      try desk.expect(["streamed": true, "cleaned_while_recording": 150, "raw": .text(text(1...23))])
    }
  }

  @Test func decodesNoMoreOfACancelledOne() async throws {
    try await withDesk { desk in
      let loading = Gate()
      desk.use(
        desk.equipment(
          speech: Task { [listener = desk.listener] () async throws -> any SpeechModel in
            await loading.pass()
            return listener
          }))
      await desk.speechGate.close()
      try await desk.hold()
      desk.microphone.send(speech(1...40))
      await loading.open()
      try await eventually("the first of its pieces is written") { await desk.listener.asked == 1 }
      desk.hand.escape()
      try await desk.reaches("cancelled")
      desk.hand.release()
      await desk.speechGate.open()
      try await desk.dictate(speech(50...50))
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(sentence(50))])
      #expect(await desk.listener.asked == 2)
    }
  }

  @Test func keepsNothingOfACancelledOneWithoutWords() async throws {
    try await withDesk { desk in
      await desk.speechGate.close()
      try await desk.dictate([Float](repeating: 0.03, count: 32_000))
      try await eventually("it is being written") { await desk.listener.asked == 1 }
      desk.hand.escape()
      try await desk.reaches("cancelled")
      await desk.speechGate.open()
      try await desk.dictate(speech(1...1))
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(sentence(1))])
    }
  }

  @Test func recordsHandsFreeAfterTwoTapsAndForgetsASingleOne() async throws {
    try await withDesk { desk in
      desk.hand.tap()
      try await eventually("the first tap is over") { desk.microphone.openAfterStops == [DictationKeys.doubleTap] }
      #expect(desk.status["state"] == "idle" || desk.status == [:])
      desk.hand.press()
      try await eventually("the microphone is open") { desk.microphone.isOpen }
      desk.microphone.send(speech(1...1))
      desk.hand.wait(0.1)
      desk.hand.release()
      try await desk.reaches("recording")
      #expect(desk.status["hands_free"] == true)
      desk.microphone.send(speech(2...2))
      desk.hand.wait(5)
      desk.hand.tap()
      try await desk.reaches("idle")
      try desk.expect(["trigger": "latched", "raw": .text(text(1...2))])
    }
  }

  @Test func escapeCancelsAndUndoGoesOnWithWhatWasSaid() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      desk.hand.escape()
      try await desk.reaches("cancelled")
      #expect(!desk.microphone.isOpen && desk.mac.events == ["resume music"])
      desk.hand.release()

      desk.hand.undo()
      try await desk.reaches("recording")
      #expect(desk.status["hands_free"] == true)
      desk.microphone.send(speech(2...2))
      desk.hand.tap()
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(text(1...2)), "outcome": "pasted"])
      #expect(desk.mac.pasted.count == 1)
    }
  }

  @Test func showsTheFinishedPiecesOfASlowModel() async throws {
    try await withDesk { desk in
      var slow = desk.equipment()
      slow.previews = false
      desk.use(slow)
      try await desk.hold()
      desk.microphone.send(speech(1...21))
      try await eventually("two pieces of eight sentences") { desk.status["words"] == 160 }
    }
  }

  @Test func theNextOneShowsNothingOfACancelledOne() async throws {
    try await withDesk { desk in
      await desk.speechGate.close()
      try await desk.hold()
      desk.microphone.send(speech(1...5))
      try await eventually("its words are asked for") { await desk.listener.asked == 1 }
      desk.hand.escape()
      try await desk.reaches("cancelled")
      desk.hand.release()
      try await desk.hold()
      await desk.speechGate.open()
      try await eventually("they come") { await desk.listener.answered == 1 }
      desk.microphone.move(to: "AirPods")
      try await eventually("what comes after them shows") { desk.status["notice"] != nil }
      #expect(desk.status["words"] == nil)
    }
  }

  @Test func aCancelledOneIsForgottenAfterAWhile() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      desk.hand.escape()
      try await desk.reaches("cancelled")
      desk.hand.release()
      desk.hand.wait(6)
      try await desk.reaches("idle")
      desk.hand.undo()
      try await desk.dictate(speech(2...2))
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(text(2...2))])
    }
  }

  /// `isLate`: v2t knows it is over from the key alone, before the recorder is told.
  @Test(arguments: [false, true]) func escapeBeforeThePasteLeavesNothingBehind(isLate: Bool) async throws {
    try await withDesk { desk in
      await desk.mac.gate.close()
      try await desk.dictate(speech(1...1))
      try await eventually("it is about to be pasted") { desk.mac.pastes.begun == 1 }
      let tell = desk.hand.escape(isLate: isLate)
      await desk.mac.gate.open()
      try await eventually("it is not wanted") { desk.mac.pastes.declined == 1 }
      if isLate { tell() }
      try await desk.reaches("cancelled")
      try await desk.dictate(speech(2...2))
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(text(2...2))])
      #expect(desk.mac.pasted.count == 1)
    }
  }

  @Test func escapeWhileItIsWrittenDropsTheText() async throws {
    try await withDesk { desk in
      await desk.speechGate.close()
      try await desk.dictate(speech(1...1))
      try await desk.reaches("transcribing")
      desk.hand.escape()
      try await desk.reaches("cancelled")
      await desk.speechGate.open()
      try await desk.dictate(speech(2...2))
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(text(2...2))])
      #expect(await desk.cleaner.asked == [text(2...2)])
    }
  }

  @Test func showsNoMoreWordsSoFarOnceTheKeyIsLetGo() async throws {
    try await withDesk { desk in
      await desk.speechGate.close()
      try await desk.hold()
      desk.microphone.send(speech(1...5))
      try await eventually("the words so far are written") { await desk.listener.asked == 1 }
      desk.microphone.send(speech(6...10))  // enough for them to be due again
      desk.hand.release()
      try await desk.reaches("transcribing")
      await desk.speechGate.open()
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(text(1...10)), "streamed": false])
      #expect(await desk.listener.asked == 2, "once for the words so far, once for the text")
    }
  }

  @Test func saysTheRecordingIsOverWhileAPieceOfItIsStillWritten() async throws {
    try await withDesk { desk in
      await desk.speechGate.close()
      try await desk.hold()
      desk.microphone.send(speech(1...40))
      try await eventually("the first of its pieces is written") { await desk.listener.asked == 1 }
      desk.hand.release()
      try await desk.reaches("transcribing")
      #expect(await desk.listener.answered == 0)
      await desk.speechGate.open()
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(text(1...40))])
    }
  }

  @Test func saysItLoadsWhileTheModelsAreNotReady() async throws {
    try await withDesk { desk in
      let speech = Gate(), cleanup = Gate()
      desk.use(
        desk.equipment(
          speech: Task { [listener = desk.listener] in
            await speech.pass()
            return listener
          },
          cleaner: Task { [cleaner = desk.cleaner] in
            await cleanup.pass()
            return cleaner
          }))
      try await eventually("it loads") { desk.status["stt_loading"] == true && desk.status["cleanup_loading"] == true }
      #expect(desk.status["state"] == "idle")
      try await desk.dictate(V2TDictationTests.speech(1...1))
      try await desk.reaches("loading-stt")
      await desk.speechGate.close()
      await speech.open()
      try await desk.reaches("transcribing")
      await desk.speechGate.open()
      try await desk.reaches("loading-cleanup")
      await cleanup.open()
      try await desk.reaches("idle")
      #expect(desk.mac.pasted.count == 1)
      try await eventually("it no longer does") { desk.status["cleanup_loading"] == false }
    }
  }

  @Test func theIdleWakeEndsBeforeTheTranscriptionClockStarts() async throws {
    try await withDesk { desk in
      let waking = Gate()
      var equipment = desk.equipment()
      equipment.wakeSpeech = { _ in await waking.pass() }
      desk.use(equipment)
      await desk.speechGate.close()
      try await desk.dictate(speech(1...1))
      try await desk.reaches("loading-stt")
      #expect(desk.status["stt_wait_since"] != nil)
      #expect(desk.status["stt_after_update"] == false)
      #expect(await desk.listener.asked == 0)
      await waking.open()
      try await desk.reaches("transcribing")
      #expect(desk.status["stt_wait_since"] == nil)
      await desk.speechGate.open()
      try await desk.reaches("idle")
      #expect(desk.mac.pasted.count == 1)
    }
  }

  @Test func onlyTheFirstLoadOfThisModelSinceAnUpdateGetsAnExplanation() async throws {
    try await withDesk(isBare: true) { desk in
      var earlier = SpeechLoads(folder: desk.folder, version: "1.0")
      #expect(!earlier.afterUpdate("one"))
      earlier.loaded("one")
      var next = SpeechLoads(folder: desk.folder, version: "1.1")
      #expect(next.afterUpdate("one"))
      #expect(!next.afterUpdate("two"))
      // A failed attempt does not consume the explanation.
      #expect(SpeechLoads(folder: desk.folder, version: "1.1").afterUpdate("one"))
      next.loaded("one")
      #expect(!SpeechLoads(folder: desk.folder, version: "1.1").afterUpdate("one"))
    }
  }

  @Test func saysItLoadsOnlyWhatTheDictationWaitsFor() async throws {
    try await withDesk { desk in
      let cleanup = Gate()
      desk.use(
        desk.equipment(
          cleaner: Task { [cleaner = desk.cleaner] in
            await cleanup.pass()
            return cleaner
          }))
      try await eventually("the speech model is loaded") { desk.status["stt_loading"] == false }
      await desk.speechGate.close()
      desk.mac.bringToFront("Terminal")  // where a dictation is not cleaned
      try await desk.dictate(speech(1...1))
      try await desk.reaches("transcribing")
      #expect(desk.status["cleanup_loading"] == true)
      await desk.speechGate.open()
      try await desk.reaches("idle")
      await cleanup.open()
    }
  }

  @Test func saysAModelIsLoadedAfterTheOtherFailed() async throws {
    try await withDesk { desk in
      let cleanup = Gate()
      desk.use(
        desk.equipment(
          speech: Task { throw Failed(description: "no disk") },
          cleaner: Task { [cleaner = desk.cleaner] in
            await cleanup.pass()
            return cleaner
          }))
      try await desk.reaches("error")
      #expect(desk.status["cleanup_loading"] == true)
      await cleanup.open()
      try await eventually("it no longer loads") { desk.status["cleanup_loading"] == false }
      #expect(desk.status["state"] == "error" && desk.status["error"] == "The speech model did not load: no disk")
    }
  }

  @Test(arguments: ["speech", "cleanup", "paste"]) func keepsWhatItCouldNotPaste(problem: String) async throws {
    try await withDesk { desk in
      switch problem {
      case "speech": desk.use(desk.equipment(speech: Task { throw Failed(description: "no disk") }))
      case "cleanup": desk.use(desk.equipment(cleaner: Task { throw Failed(description: "no disk") }))
      default: desk.mac.failToPaste("no disk")
      }
      try await desk.dictate(speech(1...1))
      try await desk.reaches("error")
      let error = [
        "speech": "The speech model did not load: no disk", "cleanup": "The cleanup model did not load: no disk",
        "paste": "no disk",
      ][problem]!
      #expect(desk.status["error"] == .text(error) && desk.mac.pasted == [])
      try desk.expect(["outcome": .text("error: \(error)"), "raw": problem == "speech" ? nil : .text(text(1...1))])
      #expect(Recordings(in: desk.folder).all().count == 1)
    }
  }

  @Test func asksAMicrophoneThatRefusedOnceAgain() async throws {
    try await withDesk { desk in
      desk.mac.bringToFront("Terminal")  // where a dictation is not cleaned
      desk.microphone.fail("busy", times: 1)
      try await desk.dictate(speech(1...1))
      try await desk.reaches("idle")
      #expect(desk.mac.pasted == [text(1...1)] && desk.microphone.startsAsked == 2)
      #expect(desk.microphone.openAfterStops == [0, 0], "closed before the second try")
    }
  }

  @Test func undoWithoutAMicrophoneWritesWhatWasSaidBefore() async throws {
    try await withDesk { desk in
      desk.mac.bringToFront("Terminal")  // where a dictation is not cleaned
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      desk.hand.escape()
      try await desk.reaches("cancelled")
      desk.hand.release()

      desk.microphone.fail("no access")
      desk.hand.undo()
      try await eventually("it is pasted") { desk.mac.pasted == [text(1...1)] }
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(text(1...1)), "outcome": "pasted"])
    }
  }

  @Test func sendsTheUserToSettingsOnceForAMicrophoneThatGivesNothing() async throws {
    try await withDesk { desk in
      desk.microphone.fail("no access")
      desk.hand.wait(10)
      desk.hand.press()
      try await desk.reaches("error")
      #expect(
        desk.status["error"]
          == "Microphone unavailable: no access. If you just granted Microphone permission, restart v2t.")
      desk.hand.wait(1)
      desk.hand.release()

      desk.microphone.fail(nil)
      try await desk.dictate([Float](repeating: 0, count: 16_000))
      try await desk.reaches("error")
      try desk.expect([
        "outcome": "error: No audio captured. Check Microphone permission, then restart the launching app.", "raw": nil,
      ])
      #expect(desk.mac.events == ["open settings", "resume music"])
    }
  }

  @Test func warnsOfAMicrophoneThatHeardNoSpeech() async throws {
    try await withDesk { desk in
      try await desk.dictate((0..<32_000).map { $0 % 2 == 0 ? 0.004 : -0.004 })
      try await desk.reaches("idle")
      guard case .text(let warning)? = desk.status["warning"] else { throw Failed(description: "no warning") }
      #expect(warning.hasPrefix("Near-silent audio from Studio Display"))
      try desk.expect(["outcome": "error: no speech detected", "level_warning": .text(warning)])
      #expect(desk.mac.events == ["notify v2t: check your microphone", "resume music"])
      try await desk.hold()
      #expect(desk.status["warning"] == "", "the next one starts afresh")
    }
  }

  @Test func saysThatTheMicrophoneGivesNothingUntilItDoes() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send([Float](repeating: 0, count: 16_000))
      #expect(desk.status["notice"] == nil, "a headset may still be connecting")
      try await eventually("the notice") { desk.status["notice"] == "No sound from Studio Display" }
      desk.microphone.send(speech(1...1))
      try await eventually("it is gone") { desk.status["notice"] == nil }
      #expect(desk.status["state"] == "recording")
    }
  }

  @Test func remembersThroughUndoWhetherTheMicrophoneGaveSound() throws {
    let microphone = Microphone()
    for (sound, block) in [(false, [Float](repeating: 0, count: 160)), (true, speech(1...1))] {
      let cancelled = Take(1, app: nil, from: microphone)
      _ = cancelled.hear(block)
      #expect(Take(2, app: nil, from: microphone, after: cancelled).hasSound == sound)
    }
  }

  @Test func saysWhichMicrophoneTookOver() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.move(to: "MacBook Pro Microphone")
      try await eventually("the notice") { desk.status["notice"] == "Switched to MacBook Pro Microphone" }
      desk.microphone.send(speech(1...1))
      desk.hand.release()
      try await desk.reaches("idle")
      try desk.expect(["device": "Studio Display", "input_switched_to": "MacBook Pro Microphone"])
    }
  }

  @Test func saysThatThereIsNoMicrophoneUntilThereIsOne() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      desk.microphone.move(to: nil)
      try await eventually("the notice") { desk.status["notice"] == "No microphone, trying again" }
      try await Task.sleep(for: .seconds(4.2))  // as long as the others are shown
      #expect(desk.status["notice"] == "No microphone, trying again")
      desk.microphone.move(to: "MacBook Pro Microphone")
      try await eventually("another took over") { desk.status["notice"] == "Switched to MacBook Pro Microphone" }
      desk.microphone.send(speech(2...2))
      desk.hand.release()
      try await desk.reaches("idle")
      try desk.expect(["device": "Studio Display", "input_switched_to": "MacBook Pro Microphone"])
    }
  }

  @Test(arguments: [
    (["Desk Mic"], "Switched to Desk Mic"), ([nil], "No microphone, trying again"),
    (["Desk Mic", nil], "No microphone, trying again"),
  ] as [([String?], String)])
  func saysWhatBecameOfAMicrophoneThatWentBeforeTheKeyWasHeldForLong(moves: [String?], notice: String) async throws {
    try await withDesk { desk in
      desk.hand.wait(10)
      desk.hand.press()
      try await eventually("the microphone is open") { desk.microphone.isOpen }
      for name in moves { desk.microphone.move(to: name) }
      desk.hand.wait(1)
      try await desk.reaches("recording")
      try await eventually("the notice") { desk.status["notice"] == .text(notice) }
    }
  }

  @Test func saysWhichMicrophoneStandsInForAMissingOne() async throws {
    try await withDesk { desk in
      desk.microphone.miss(insteadOf: "MacBook Pro Microphone")
      try await desk.hold()
      try await eventually("the notice") { desk.status["notice"] == "Microphone missing, using MacBook Pro Microphone" }
      desk.microphone.send(speech(1...1))
      desk.hand.release()
      try await desk.reaches("idle")
      desk.microphone.miss(insteadOf: nil)
      try await desk.hold()
      #expect(desk.status["notice"] == nil)
    }
  }

  @Test func keepsNothingAndTouchesNothingWhereTheSettingsSaySo() async throws {
    try await withDesk { desk in
      var settings = Settings()
      (settings.saveHistory, settings.keepLastAudio, settings.favourDictionary, settings.pauseMusic) = (false, false, false, true)
      try "Qwen\n".write(to: desk.folder.dictionary, atomically: true, encoding: .utf8)
      _ = try Recordings(in: desk.folder).keep([0.1], from: Date(), count: 1)
      desk.use(desk.equipment(settings))
      try await eventually("those there are go at once") { Recordings(in: desk.folder).all().isEmpty }
      desk.mac.bringToFront("Terminal")
      try await desk.dictate(speech(1...1))
      try await desk.reaches("idle")
      #expect(desk.mac.pasted == [text(1...1)], "nothing is cleaned in a terminal")
      #expect(try desk.rows().isEmpty && Recordings(in: desk.folder).all().isEmpty)
      #expect(await desk.listener.favoured == [])
      #expect(desk.mac.events == ["pause music", "resume music"])
    }
  }

  @Test func keepsNoAudioOnceThatIsTurnedOffWhileItRecords() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      var settings = Settings()
      settings.keepLastAudio = false
      desk.use(desk.equipment(settings))
      desk.hand.release()
      try await desk.reaches("idle")
      try desk.expect(["outcome": "pasted"])
      let recordings = Recordings(in: desk.folder)
      #expect(recordings.all().isEmpty && !FileManager.default.fileExists(atPath: recordings.last.path))
    }
  }

  /// Puts there what a crash leaves of a dictation.
  private func leave(_ samples: [Float], in folder: StoreFolder) throws {
    try FileManager.default.createDirectory(at: folder.unfinished, withIntermediateDirectories: true)
    let grown = Recordings.wav([]) + Recordings.wav(samples).dropFirst(44)  // its header names no length
    try grown.write(to: folder.unfinished.appendingPathComponent("2026-12-24T10-00-00Z-0123abcd.wav"))
  }

  @Test func whatWasSaidBeforeACrashIsInTheHistoryAfterTheNextStart() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send(speech(1...2))
      try await eventually("it is on disk while it goes on") {
        try Unfinished.left(in: desk.folder).first.flatMap(Unfinished.read)?.count == speech(1...2).count
      }
      let crashed = desk.folder.unfinished
      try await withDesk(before: {
        try FileManager.default.createDirectory(at: $0.run, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: crashed, to: $0.unfinished)
      }) { next in
        let file = Unfinished.left(in: next.folder)
        try await eventually("it is told") { next.mac.events.contains("notify v2t stopped while you were dictating") }
        let made = try #require(file.first.flatMap(Unfinished.date) ?? Unfinished.date(of: Unfinished.left(in: desk.folder)[0]))
        try next.expect([
          "ts": .text(History.time(made)), "trigger": nil, "device": nil, "audio_s": 2.4, "raw": .text(text(1...2)),
          "clean": .text(text(1...2).replacingOccurrences(of: "so", with: "So")), "paste_s": nil, "outcome": "recovered",
        ])
        #expect(next.mac.pasted == [], "the cursor is somewhere else by now")
        #expect(Unfinished.left(in: next.folder) == [] && Recordings(in: next.folder).all().count == 1)
      }
    }
  }

  @Test(arguments: ["pasted", "failed", "cancelled", "stopped"]) func leavesNoFileOfADictationThatIsOver(end: String) async throws {
    try await withDesk { desk in
      try await desk.reaches("idle")
      if end == "failed" { desk.mac.failToPaste("no") }
      await desk.mac.gate.close()
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      if end == "stopped" {
        await desk.finish()
      } else {
        desk.hand.release()
        try await eventually("all of it is on disk") { Unfinished.left(in: desk.folder).count == 1 }
        if end == "cancelled" { desk.hand.escape() }
        await desk.mac.gate.open()
        try await desk.reaches(["pasted": "idle", "failed": "error"][end] ?? end)
      }
      #expect(Unfinished.left(in: desk.folder) == [])
    }
  }

  /// What v2t finds there as it starts with the settings `change` makes, until `body` returns.
  private func start(_ desk: Desk, _ change: (inout Settings) -> Void, _ body: () async throws -> Void) async throws {
    var settings = Settings()
    change(&settings)
    let recorder = Recorder(
      desk.equipment(settings), in: desk.folder, version: "", microphone: desk.microphone, ownMicrophone: desk.ownMicrophone,
      desktop: desk.mac) { nil }
    try await body()
    await recorder.finish()
  }
  private func names(_ files: [URL]) -> [String] { files.map(\.lastPathComponent) }

  @Test func triesOneThatCrashesV2TOnceMoreAndNoMore() async throws {
    try await withDesk(isBare: true, before: { try leave(speech(1...1), in: $0) }) { desk in
      await desk.speechGate.close()
      try await start(desk, { $0.keepLastAudio = false }) {
        try await eventually("it is being written") { await desk.listener.asked == 1 }
        let file = try #require(Unfinished.left(in: desk.folder).first)
        #expect(file.lastPathComponent == "2026-12-24T10-00-00Z-0123abcd~1.wav", "what a crash now would leave")
        // which the start after that finds, and a crash in that one too
        let again = try #require(try Unfinished.nextTry(file))
        #expect(names(Unfinished.left(in: desk.folder)) == ["2026-12-24T10-00-00Z-0123abcd~2.wav"])
        #expect(try Unfinished.nextTry(again) == nil && Unfinished.left(in: desk.folder) == [])
        await desk.speechGate.open()
      }
    }
  }

  @Test func leavesItThereUntilTheHistoryHasItsText() async throws {
    try await withDesk(isBare: true, before: { try leave(speech(1...1), in: $0) }) { desk in
      let left = Unfinished.left(in: desk.folder), history = desk.folder.history
      try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)  // no database can be there
      for time in 1...3 {
        try await start(desk, { $0.keepLastAudio = false }) {
          try await eventually("it is transcribed") { await desk.listener.asked == time }
        }
        #expect(names(Unfinished.left(in: desk.folder)) == names(left) && desk.mac.events.allSatisfy { !$0.hasPrefix("notify") })
      }
      try FileManager.default.removeItem(at: history)
      try await start(desk, { $0.keepLastAudio = false }) {
        try await eventually("it is told") { desk.mac.events.contains("notify v2t stopped while you were dictating") }
      }
      try desk.expect(["outcome": "recovered"])
      #expect(Unfinished.left(in: desk.folder) == [])
    }
  }

  @Test func tellsOfAKeptRecordingWhoseTextTheHistoryCannotTake() async throws {
    try await withDesk(isBare: true, before: { try leave(speech(1...1), in: $0) }) { desk in
      try FileManager.default.createDirectory(at: desk.folder.history, withIntermediateDirectories: true)
      try await start(desk, { _ in }) {
        try await eventually("it is told") { desk.mac.events.contains("notify v2t stopped while you were dictating") }
      }
      #expect(Unfinished.left(in: desk.folder) == [])
      #expect(names(Recordings(in: desk.folder).all()) == ["2026-12-24T10-00-00Z.wav"])
    }
  }

  @Test func keepsTheRecordingWhereThereIsNoHistory() async throws {
    try await withDesk(isBare: true, before: { try leave(speech(1...1), in: $0) }) { desk in
      try await start(desk, { $0.saveHistory = false }) {
        try await eventually("it is told") { !desk.mac.events.isEmpty }
      }
      #expect(names(Recordings(in: desk.folder).all()) == ["2026-12-24T10-00-00Z.wav"] && Unfinished.left(in: desk.folder) == [])
      #expect(await desk.listener.asked == 0)
    }
  }

  @Test func saysNothingOfSilenceThatACrashCutOff() async throws {
    try await withDesk(before: { try leave([Float](repeating: 0, count: 16_000), in: $0) }) { desk in
      try await eventually("it is gone") { Unfinished.left(in: desk.folder) == [] }
      await desk.finish()
      #expect(try desk.rows() == [] && !desk.mac.events.contains { $0.hasPrefix("notify") })
    }
  }

  @Test func finishesARecordingWithTheModelsItBeganWith() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      var settings = Settings()
      settings.cleanupEnabled = false
      let loading = Gate()
      desk.use(
        desk.equipment(
          settings,
          speech: Task {
            await loading.pass()
            throw Failed(description: "gone")
          }))
      desk.hand.release()
      try await desk.reaches("idle")
      try desk.expect(["outcome": "pasted", "processing_mode": "cleanup"])
      #expect(desk.status["cleanup"] == "off")
      await loading.open()
      try await desk.reaches("error")
      try await desk.dictate(speech(2...2))
      try await desk.reaches("error")
    }
  }

  @Test func loadsTheModelsOfARecordingToTheEndWhateverIsChosenMeanwhile() async throws {
    try await withDesk { desk in
      let loading = Gate()
      desk.use(
        desk.equipment(
          speech: Task { [listener = desk.listener] in
            await loading.pass()
            try Task.checkCancellation()
            return listener
          },
          cleaner: Task { [cleaner = desk.cleaner] in
            await loading.pass()
            try Task.checkCancellation()
            return cleaner
          }))
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      var settings = Settings()
      settings.mode = "strict"
      desk.use(desk.equipment(settings))
      try await eventually("the others are chosen") { desk.status["mode"] == "strict" }
      await loading.open()
      desk.hand.release()
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(sentence(1)), "outcome": "pasted", "processing_mode": "cleanup"])
    }
  }

  @Test func endsWithoutWaitingForACancelledOne() async throws {
    try await withDesk { desk in
      let speech = Gate()
      desk.use(
        desk.equipment(
          speech: Task { [listener = desk.listener] in
            await speech.pass()
            return listener
          }))
      try await desk.hold()
      desk.hand.escape()
      try await desk.reaches("cancelled")
      try await inTime("it ends") { await desk.finish() }
      await speech.open()
    }
  }

  @Test func recordsNothingOnceItIsDone() async throws {
    try await withDesk { desk in
      try await desk.reaches("idle")
      try await inTime("it is done") { await withCheckedContinuation { done in desk.whenDone { done.resume() } } }
      desk.hand.press()
      await desk.finish()
      #expect(desk.microphone.openAfterStops == [], "it was never open")
    }
  }

  @Test func letsGoOfAReplacedModelWhileTheOtherStillLoads() async throws {
    final class Model: @unchecked Sendable { weak var listener: Listener? }  // set before it is read
    try await withDesk { desk in
      let cleanup = Gate(), old = Model()
      desk.use(
        desk.equipment(
          speech: Task {
            let listener = Listener(Gate(open: true))
            old.listener = listener
            return listener
          },
          cleaner: Task { [cleaner = desk.cleaner] in
            await cleanup.pass()
            return cleaner
          }))
      try await eventually("it is loaded") { desk.status["stt_loading"] == false && desk.status["cleanup_loading"] == true }
      #expect(old.listener != nil)
      desk.use(desk.equipment())
      try await eventually("it is gone") { old.listener == nil }
      await cleanup.open()
    }
  }

  @Test func forgetsNothingNotedAtTheSameTime() {
    let take = Take(1, app: nil, from: Microphone())
    DispatchQueue.concurrentPerform(iterations: 2) { who in
      for count in 1...20_000 {
        if who == 0 { take.note { $0.switchedTo = "\(count)" } } else { take.note { $0.microphone = "\(count)" } }
      }
    }
    #expect(take.facts.switchedTo == "20000" && take.facts.microphone == "20000")
  }

  @Test func givesALevelEvery20MillisecondsWhileItShows() {
    let take = Take(1, app: nil, from: Microphone()), block = [Float](repeating: 0.5, count: 160)
    #expect(take.hear(block) == nil && take.hear(block) == nil)
    take.note { $0.isShown = true }
    #expect(take.hear([0.25, -0.25] + [Float](repeating: 0, count: 158)) == nil)
    #expect(take.hear(block) == 0.5)
    #expect(take.hear([Float](repeating: 0, count: 320)) == 0)
    #expect(take.audio().count == 960 && take.audio(from: 950).count == 10 && take.audio(from: 2000) == [])
  }

  @Test func aLogThatCannotBeWrittenEndsNothing() throws {
    log("lost", to: try #require(FileHandle(forReadingAtPath: "/dev/null")))  // no write to it succeeds
  }

  @Test func aHotkeyThatStaysOffIsToldOnceUntilItIsBack() async throws {
    try await withDesk { desk in
      try await desk.reaches("idle")
      let gone = "notify v2t: the hotkey does not work"
      for _ in 1...4 { desk.recorder.hotkey(isOn: false) }
      desk.recorder.hotkey(isOn: true)  // a blip
      for _ in 1...4 { desk.recorder.hotkey(isOn: false) }
      desk.recorder.report("until here")
      try await eventually("it checked") { desk.status["warning"] == "until here" }
      #expect(desk.status["state"] == "idle" && desk.mac.events == [])
      for _ in 1...9 { desk.recorder.hotkey(isOn: false) }
      try await desk.reaches("error")
      desk.recorder.hotkey(isOn: true)
      try await desk.reaches("idle")
      #expect(desk.mac.events == [gone])
    }
    try await withDesk { desk in  // another error stays
      let load = Gate(), problem: JSONValue = "The speech model did not load: no disk"
      desk.use(desk.equipment(speech: Task { await load.pass(); throw Failed(description: "no disk") }))
      try await eventually("it loads") { desk.status["stt_loading"] == true }
      for _ in 1...9 { desk.recorder.hotkey(isOn: false) }
      try await desk.reaches("error")
      await load.open()
      try await eventually("its load failed") { desk.status["error"] == problem }
      desk.recorder.hotkey(isOn: true)
      let isChecked = Gate()
      desk.whenDone { Task { await isChecked.open() } }
      await isChecked.pass()
      #expect(desk.status["error"] == problem)
    }
  }
}
