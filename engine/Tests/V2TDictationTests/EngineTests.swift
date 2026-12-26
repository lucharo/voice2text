import Foundation
import Testing
import V2TCore

@testable import V2TDictation
@testable import V2TStore

/// The models by the settings' names for them, each load written down.
private final class Shelf: Models, @unchecked Sendable {
  let cleanupGate = Gate(open: true)
  private let lock = NSLock(), desk: Desk
  private var log: [String] = [], isBroken = false, cleanersLoading = 0
  init(_ desk: Desk) { self.desk = desk }

  var loads: [String] { lock.withLock { log } }
  func breakDown(_ isBroken: Bool) { lock.withLock { self.isBroken = isBroken } }

  private func load(_ name: String) throws {
    // whether the last dictation is still to be pasted with the model before
    let isEarly = desk.mac.pastes.begun > desk.mac.pasted.count
    try lock.withLock {
      log.append(isEarly ? "\(name) too early" : name)
      if isBroken { throw Failed(description: "no disk") }
    }
  }
  func speech(for settings: Settings) -> ModelChoice<any SpeechModel> {
    let wake: @Sendable (any SpeechModel) async -> Void = { [self] _ in lock.withLock { log.append("wake") } }
    return ModelChoice(settings.backend, label: settings.backend.uppercased(), notice: settings.offeredSpeech.notice, wake: wake) { [self] in
      try load(settings.backend)
      return desk.listener
    }
  }
  func cleanup(for settings: Settings) -> ModelChoice<any CleanupModel> {
    let name = settings.cleanupEngine
    return ModelChoice(name, label: name.uppercased(), id: "\(name) at \(settings.ollamaURL)") { [self] in
      lock.withLock {
        cleanersLoading += 1
        if cleanersLoading > 1 { log.append("two at once") }
      }
      defer { lock.withLock { cleanersLoading -= 1 } }
      await cleanupGate.pass()
      try load(settings.cleanupEngine)
      return desk.cleaner
    }
  }
}

private func makeEngine(_ desk: Desk, _ shelf: Shelf, fixed: Settings? = nil) throws -> Engine {
  try Engine(
    in: desk.folder, version: "1.2.3", models: shelf, microphone: desk.microphone, ownMicrophone: desk.ownMicrophone,
    desktop: desk.mac, fixed: fixed
  ) { [hand = desk.hand] hotkey, _, send in
    hand.use(hotkey)
    hand.send = send
    return hand
  }
}

private func withEngine(_ body: (Desk, Shelf, Engine, Task<Engine.End, any Error>) async throws -> Void) async throws {
  try await withDesk(isBare: true) { desk in
    let shelf = Shelf(desk), hand = desk.hand, engine = try makeEngine(desk, shelf)
    let running = Task { try await engine.run() }
    try await eventually("it listens") { hand.isListening }
    try await body(desk, shelf, engine, running)
    engine.request(.end(.stop))
    _ = try await running.value
  }
}

/// One at a time: they get the process's signals.
@Suite(.serialized) struct EngineTests {
  @Test func launchFlagsStayInEffectAfterAChangeOnDisk() async throws {
    try await withDesk(isBare: true) { desk in
      var fixed = Settings()
      fixed.backend = "cohere-nano"
      fixed.cleanupEnabled = false
      let engine = try makeEngine(desk, Shelf(desk), fixed: fixed)
      let running = Task { try await engine.run() }
      try await desk.reaches("idle")
      #expect(desk.status["stt"] == "COHERE-NANO" && desk.status["cleanup"] == "off" && desk.status["reload"] == false)
      try Settings.set([("audio.device", "Desk Mic")], in: desk.folder)
      engine.request(.reload)
      engine.request(.end(.stop))
      _ = try await running.value
      #expect(desk.microphone.used == [""])
    }
  }

  @Test func usesTheMicrophoneTheSettingsName() async throws {
    try await withEngine { desk, _, engine, _ in
      try Settings.set([("audio.device", "Desk Mic")], in: desk.folder)
      engine.request(.reload)
      try await eventually("the new one") { desk.microphone.used == ["", "Desk Mic"] }
      #expect(desk.ownMicrophone.used.isEmpty, "the wake phrase is heard through the Mac's own")
    }
  }

  @Test func dictatesUntilItIsStopped() async throws {
    try await withEngine { desk, shelf, engine, running in
      try await desk.dictate(speech(1...1))
      try await desk.reaches("idle")
      #expect(desk.mac.pasted.count == 1 && desk.status["stt"] == "PARAKEET-COREML" && desk.status["cleanup"] == "MLX")
      #expect(shelf.loads.sorted() == ["mlx", "parakeet-coreml", "wake"])
      engine.request(.end(.stop))
      #expect(try await running.value == .stop)
      #expect(!desk.hand.isListening && desk.status == [:] && desk.mac.events.last == "settle")
    }
  }

  @Test func withoutTheHotkeyItListensForNothing() async throws {
    try await withDesk(isBare: true) { desk in
      try "[wake]\nenabled = true\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
      desk.hand.isAllowed = false
      let engine = try makeEngine(desk, Shelf(desk))
      try await eventually("it listens for the phrase") { desk.ownMicrophone.isOpen }
      await #expect(throws: (any Error).self) { try await engine.run() }
      try await eventually("it no longer does") { !desk.ownMicrophone.isOpen }
      #expect(desk.status == [:])
    }
  }

  @Test func aStopDropsARecordingButPastesWhatWasReleased() async throws {
    try await withEngine { desk, _, engine, running in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      engine.request(.end(.stop))
      #expect(try await running.value == .stop)
      #expect(!desk.microphone.isOpen && desk.mac.pastes.begun == 0)
      #expect(try desk.rows().isEmpty)
    }
    try await withEngine { desk, _, engine, running in
      await desk.mac.gate.close()
      try await desk.dictate(speech(1...1))
      try await eventually("it is about to be pasted") { desk.mac.pastes.begun == 1 }
      engine.request(.end(.stop))
      try await desk.reaches("stopping")
      await desk.mac.gate.open()
      #expect(try await running.value == .stop)
      #expect(desk.mac.pasted.count == 1 && desk.status == [:])
      try desk.expect(["outcome": "pasted"])
    }
  }

  @Test func aRestartWaitsForTheDictationAndAStopDoesNot() async throws {
    try await withEngine { desk, _, engine, running in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      engine.request(.restart)
      for model in ["whisper", "qwen3-asr"] {  // it still takes new settings, and more once those are in
        try "[transcription]\nbackend = \"\(model)\"\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
        engine.request(.reload)
        try await eventually("it goes on") { desk.status["stt"] == .text(model.uppercased()) }
      }
      desk.hand.release()
      #expect(try await running.value == .restart)
      #expect(desk.mac.pasted.count == 1)
    }
    try await withEngine { desk, _, engine, running in
      try await desk.hold()
      engine.request(.restart)
      engine.request(.end(.stop))
      #expect(try await running.value == .stop)
    }
  }

  /// Asks for a restart and waits until the recorder knows.
  private func askForARestart(_ desk: Desk, _ engine: Engine) async throws {
    engine.request(.restart)
    try "[transcription]\nbackend = \"whisper\"\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
    engine.request(.reload)
    try await eventually("it goes on") { desk.status["stt"] == "WHISPER" }
  }

  @Test func aRestartWaitsForTheSecondTap() async throws {
    try await withEngine { desk, _, engine, running in
      try await desk.reaches("idle")
      desk.hand.press()
      try await askForARestart(desk, engine)
      desk.hand.wait(0.1)
      desk.hand.release()
      desk.hand.wait(0.1)
      desk.hand.tap()
      try await desk.reaches("recording")
      desk.microphone.send(speech(1...1))
      desk.hand.wait(5)
      desk.hand.tap()
      #expect(try await inTime("it restarts") { try await running.value } == .restart)
      #expect(desk.mac.pasted.count == 1)
    }
    try await withEngine { desk, _, engine, running in
      try await desk.reaches("idle")
      desk.hand.press()
      try await askForARestart(desk, engine)
      desk.hand.wait(0.1)
      desk.hand.release()
      #expect(try await inTime("it restarts when none comes") { try await running.value } == .restart)
    }
  }

  @Test func aRestartComesAfterAnUndoWithoutAMicrophone() async throws {
    try await withEngine { desk, _, engine, running in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      desk.hand.escape()
      try await desk.reaches("cancelled")
      desk.hand.release()
      try await askForARestart(desk, engine)
      desk.microphone.fail("no access")
      desk.hand.undo()
      #expect(try await inTime("it restarts") { try await running.value } == .restart)
    }
  }

  @Test func waitsForNoCleanupModelItDoesNotNeed() async throws {
    try await withEngine { desk, shelf, engine, _ in
      try await eventually("both are loaded") { shelf.loads.count == 2 }
      await shelf.cleanupGate.close()
      try "[cleanup]\nengine = \"ollama\"\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
      engine.request(.reload)
      try await eventually("another loads") { desk.status["cleanup"] == "OLLAMA" }
      desk.mac.bringToFront("Terminal")
      try await desk.dictate(speech(1...1))
      try await desk.reaches("idle")
      #expect(desk.mac.pasted == [text(1...1)] && desk.status["cleanup_loading"] == true)
      await shelf.cleanupGate.open()
    }
  }

  @Test func takesNewSettingsAndLoadsOnlyAModelThatChanged() async throws {
    try await withEngine { desk, shelf, engine, _ in
      await desk.mac.gate.close()
      try await desk.dictate(speech(1...1))
      try await eventually("it is about to be pasted") { desk.mac.pastes.begun == 1 }
      let settings = "[transcription]\nbackend = \"qwen3-asr\"\n[hotkey]\nkey = \"ctrl+m\"\n"
      try settings.write(to: desk.folder.config, atomically: true, encoding: .utf8)
      engine.request(.reload)
      try await eventually("it knows") { desk.status["stt"] == "QWEN3-ASR" }
      await desk.mac.gate.open()
      try await eventually("it is loaded") { desk.status["stt_loading"] == false }
      #expect(shelf.loads.filter { $0 != "wake" }.sorted() == ["mlx", "parakeet-coreml", "qwen3-asr"])
      #expect(try desk.hand.hotkey == Hotkey("ctrl+m"))

      try (settings + "[cleanup]\nengine = \"ollama\"\n").write(to: desk.folder.config, atomically: true, encoding: .utf8)
      engine.request(.reload)
      try await eventually("it is loaded") {
        desk.status["cleanup"] == "OLLAMA" && desk.status["cleanup_loading"] == false && desk.status["stt_loading"] == false
      }
      #expect(shelf.loads.filter { $0 != "wake" }.sorted() == ["mlx", "ollama", "parakeet-coreml", "qwen3-asr"])
    }
  }

  @Test func loadsAModelOfTheSameNameAgainWhereItIsAnother() async throws {
    try await withEngine { desk, shelf, engine, _ in
      try await eventually("both are loaded") { shelf.loads.count == 2 && desk.status["cleanup_loading"] == false }
      try "[ollama]\nurl = \"http://other:11434\"\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
      engine.request(.reload)
      try await eventually("it is loaded") { shelf.loads.count == 3 && desk.status["cleanup_loading"] == false }
      #expect(shelf.loads.last == "mlx")
      try await desk.dictate(speech(1...1))
      try await desk.reaches("idle")
      #expect(try desk.rows()[0]["cleanup_model"] == "mlx")
    }
  }

  @Test func saysThatAModelStandsInUntilTheNextDictation() async throws {
    try await withEngine { desk, _, engine, _ in
      try await desk.reaches("idle")
      #expect(desk.status["warning"] == "")
      try "[transcription]\nbackend = \"whisper\"\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
      engine.request(.reload)
      let notice = "v2t no longer has Whisper, so it uses Parakeet v3."
      try await eventually("it says so") { desk.status["warning"] == .text(notice) }
      try await desk.dictate(speech(1...1))
      try await eventually("it is pasted") { desk.mac.pasted.count == 1 && desk.status["state"] == "idle" }
      #expect(desk.status["warning"] == "")
    }
  }

  @Test func loadsOnlyTheLastOfTwoChoices() async throws {
    try await withEngine { desk, shelf, engine, _ in
      try await eventually("both are loaded") { shelf.loads.count == 2 }
      await desk.mac.gate.close()
      try await desk.dictate(speech(1...1))
      try await eventually("it is about to be pasted") { desk.mac.pastes.begun == 1 }
      for model in ["whisper", "qwen3-asr"] {
        try "[transcription]\nbackend = \"\(model)\"\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
        engine.request(.reload)
        try await eventually("it knows") { desk.status["stt"] == .text(model.uppercased()) }
      }
      await desk.mac.gate.open()
      try await eventually("it is loaded") { desk.status["stt_loading"] == false }
      #expect(shelf.loads.filter { $0 != "wake" }.sorted() == ["mlx", "parakeet-coreml", "qwen3-asr"])
    }
  }

  @Test func loadsAModelOnceTheOneItReplacesHasLoaded() async throws {
    try await withEngine { desk, shelf, engine, _ in
      try await eventually("both are loaded") { shelf.loads.count == 2 }
      await shelf.cleanupGate.close()
      for model in ["ollama", "apple"] {
        try "[cleanup]\nengine = \"\(model)\"\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
        engine.request(.reload)
        try await eventually("it knows") { desk.status["cleanup"] == .text(model.uppercased()) }
        desk.mac.bringToFront("Terminal")  // where a dictation is not cleaned
        try await desk.dictate(speech(1...1))
        try await desk.reaches("idle")
      }
      await shelf.cleanupGate.open()
      try await eventually("it is loaded") { desk.status["cleanup_loading"] == false }
      #expect(shelf.loads.filter { $0 != "wake" }.dropFirst(2) == ["ollama", "apple"])
    }
  }

  @Test func keepsTheOldSettingsWhereTheNewOnesDoNotLoad() async throws {
    try await withEngine { desk, _, engine, _ in
      try await desk.reaches("idle")
      try "[behavior\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
      engine.request(.reload)
      try await eventually("it says so") {
        if case .text(let warning)? = desk.status["warning"] { warning.hasPrefix("config.toml does not load") } else { false }
      }
      try await desk.dictate(speech(1...1))
      try await desk.reaches("idle")
      #expect(desk.mac.pasted.count == 1)
    }
  }

  @Test func triesAModelThatDidNotLoadAgainWithTheSettings() async throws {
    try await withEngine { desk, shelf, engine, _ in
      try await eventually("both are loaded") { shelf.loads.count == 2 && desk.status["stt_loading"] == false }
      shelf.breakDown(true)
      try "[transcription]\nbackend = \"qwen3-asr\"\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
      engine.request(.reload)
      try await desk.reaches("error")
      #expect(desk.status["error"] == "The speech model did not load: no disk")
      shelf.breakDown(false)
      engine.request(.reload)
      try await eventually("it is loaded") { desk.status["state"] == "idle" && desk.status["stt_loading"] == false }
      #expect(shelf.loads.suffix(2) == ["qwen3-asr", "qwen3-asr"])
    }
  }

  #if os(macOS)  // Linux gives an ignored signal to nobody
  @Test func hearsTheSignalsTheMacAppSends() async throws {
    try await withEngine { desk, _, _, running in
      try "[transcription]\nbackend = \"whisper\"\n".write(to: desk.folder.config, atomically: true, encoding: .utf8)
      try await eventually("it takes the settings") {
        kill(getpid(), SIGHUP)
        return desk.status["stt"] == "WHISPER"
      }
      try await eventually("nothing loads") { desk.status["state"] == "idle" && desk.status["stt_loading"] == false }
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      desk.hand.escape()
      try await desk.reaches("cancelled")
      desk.hand.release()
      kill(getpid(), SIGUSR1)
      try await desk.reaches("recording")
      kill(getpid(), SIGUSR2)
      desk.hand.tap()
      #expect(try await running.value == .restart)
      #expect(desk.mac.pasted.count == 1)
    }
  }
  #endif
}
