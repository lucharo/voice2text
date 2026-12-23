import Foundation
import Testing
import V2TCleanup
import V2TCore
import V2TPieces

@testable import V2TDictation
@testable import V2TStore

/// Holds whoever waits until it is opened.
private actor Gate {
  private var isOpen: Bool, waiting: [CheckedContinuation<Void, Never>] = []
  init(open: Bool = false) { isOpen = open }

  func close() { isOpen = false }
  func open() {
    isOpen = true
    let all = waiting
    waiting = []
    for one in all { one.resume() }
  }
  func pass() async {
    if !isOpen { await withCheckedContinuation { waiting.append($0) } }
  }
}

private struct Failed: LocalizedError, CustomStringConvertible {
  let description: String
  var errorDescription: String? { description }
}

/// What the user says: sentence `n` is a second of a hum at a level of its own, then a pause.
private func speech(_ sentences: ClosedRange<Int>) -> [Float] {
  sentences.flatMap { n in
    (0..<16_000).map { $0 % 2 == 0 ? level(n) : -level(n) } + [Float](repeating: 0, count: 3200)
  }
}
private func level(_ n: Int) -> Float { 0.1 + Float(n) / 100 }
private func sentence(_ n: Int) -> String { "so this is sentence \(n) of all the ones said." }
private func text(_ sentences: ClosedRange<Int>) -> String { sentences.map(sentence).joined(separator: " ") }

/// Writes down what `speech` says.
private actor Listener: SpeechModel {
  nonisolated let cutter = PieceCutter.mac, gate: Gate
  private(set) var favoured: [String] = []
  init(_ gate: Gate) { self.gate = gate }

  func favour(_ terms: [String]) { favoured = terms }
  func transcribe(_ samples: [Float]) async throws -> String {
    await gate.pass()
    var said: [Int] = [], wasQuiet = true
    for sample in samples {
      if wasQuiet, abs(sample) > 0.05 { said.append(Int(((abs(sample) - 0.1) * 100).rounded())) }
      wasQuiet = abs(sample) <= 0.05
    }
    return said.map(sentence).joined(separator: " ")
  }
}

/// Starts each sentence with a capital.
private actor Cleaner: CleanupModel {
  private(set) var asked: [String] = [], vocabulary: [String] = []
  func reply(to chunk: String, mode: CleanupMode, vocabulary: [String]) -> CleanupReply {
    asked.append(chunk)
    self.vocabulary = vocabulary
    return CleanupReply(chunk.replacingOccurrences(of: "so this", with: "So this"))
  }
}

private final class Microphone: AudioInput, @unchecked Sendable {
  private let lock = NSLock()
  private var hear: (@Sendable ([Float]) -> Void)?, switched: (@Sendable (String) -> Void)?
  private var problem: String?, stops: [Double] = []

  var isOpen: Bool { lock.withLock { hear != nil } }
  var openAfterStops: [Double] { lock.withLock { stops } }
  func fail(_ problem: String?) { lock.withLock { self.problem = problem } }

  func start(hear: @escaping @Sendable ([Float]) -> Void, switched: @escaping @Sendable (String) -> Void) throws -> String {
    try lock.withLock {
      if let problem { throw Failed(description: problem) }
      (self.hear, self.switched) = (hear, switched)
      return "Studio Display"
    }
  }
  func stop(keepOpenFor seconds: Double) {
    lock.withLock {
      hear = nil
      stops.append(seconds)
    }
  }
  func send(_ samples: [Float]) {
    let hear = lock.withLock { self.hear }
    for start in stride(from: 0, to: samples.count, by: 1600) {
      hear?(Array(samples[start..<min(start + 1600, samples.count)]))
    }
  }
  func move(to name: String) { lock.withLock { switched }?(name) }
}

private final class Mac: Desktop, @unchecked Sendable {
  let gate = Gate(open: true)
  private let lock = NSLock()
  private var texts: [String] = [], log: [String] = [], asked = 0, declined = 0
  private var front = FrontApp(name: "Notes", bundle: "com.apple.Notes"), problem: String?

  var pasted: [String] { lock.withLock { texts } }
  var events: [String] { lock.withLock { log } }
  /// Pastes begun, and those that were wanted no more.
  var pastes: (begun: Int, declined: Int) { lock.withLock { (asked, declined) } }
  func bringToFront(_ name: String) { lock.withLock { front = FrontApp(name: name, bundle: nil) } }
  func failToPaste(_ problem: String) { lock.withLock { self.problem = problem } }

  func frontApp() -> FrontApp? { lock.withLock { front } }
  func paste(_ text: String, isWanted: @escaping @Sendable () -> Bool) async throws {
    lock.withLock { asked += 1 }
    await gate.pass()
    if let problem = lock.withLock({ problem }) { throw Failed(description: problem) }
    let isWanted = isWanted()
    lock.withLock { if isWanted { texts.append(text) } else { declined += 1 } }
  }
  func notify(_ title: String, _ text: String) { add("notify \(title)") }
  func openMicrophoneSettings() { add("open settings") }
  func pauseMusic() { add("pause music") }
  func resumeMusic() { add("resume music") }
  private func add(_ event: String) { lock.withLock { log.append(event) } }
}

/// v2t from the keys to the paste, with a made-up microphone, models and Mac, and files in a folder of its own.
private final class Desk: @unchecked Sendable {
  let folder: StoreFolder, microphone = Microphone(), mac = Mac()
  let speechGate = Gate(open: true), listener: Listener, cleaner = Cleaner()
  private let lock = NSLock()
  private var keys = DictationKeys(hotkey: .modifier("fn")), recorder: Recorder!
  private var now = 100.0

  init(_ folder: StoreFolder) {
    self.folder = folder
    listener = Listener(speechGate)
    recorder = Recorder(equipment(), in: folder, version: "1.2.3", microphone: microphone, desktop: mac) { [weak self] id in
      self.map { desk in desk.lock.withLock { desk.keys.end(id) } } ?? false
    }
  }

  func equipment(
    _ settings: Settings = Settings(), speech: Task<any SpeechModel, any Error>? = nil,
    cleaner: Task<any CleanupModel, any Error>? = nil
  ) -> Equipment {
    let own = Task { [cleaner = self.cleaner] () async throws -> any CleanupModel in cleaner }
    var equipment = Equipment(
      settings: settings, speech: speech ?? Task { [listener] () async throws -> any SpeechModel in listener },
      cleaner: settings.cleanupEnabled ? cleaner ?? own : nil)
    (equipment.speechName, equipment.cleanerName) = ("parakeet-v3", "qwen")
    (equipment.speechLabel, equipment.cleanerLabel) = ("Parakeet v3", "Qwen3.5")
    return equipment
  }
  func use(_ equipment: Equipment) { recorder.use(equipment) }

  // MARK: the user

  private func key(_ kind: KeyEvent.Kind, _ code: Int, _ flags: UInt64 = 0) -> [DictationCommand] {
    lock.withLock { keys.handle(KeyEvent(kind, code: code, flags: flags, isRepeat: false, at: now)).commands }
  }
  private func perform(_ commands: [DictationCommand]) { for command in commands { recorder.perform(command) } }
  func press() { perform(key(.modifier, 63, 1 << 23)) }
  func release() { perform(key(.modifier, 63)) }
  func wait(_ seconds: Double) {
    now += seconds
    perform(lock.withLock { keys.advance(to: now) })
  }
  func tap() {
    press()
    wait(0.1)
    release()
    wait(0.1)
  }
  /// `isLate`: the recorder has yet to hear of it, until what is returned is called.
  @discardableResult func escape(isLate: Bool = false) -> () -> Void {
    let commands = key(.down, 53) + key(.up, 53)
    if !isLate { perform(commands) }
    return { [self] in perform(commands) }
  }
  func undo() { perform(lock.withLock { keys.undo(at: now) }) }

  /// Holds the hotkey until the recording shows.
  func hold() async throws {
    wait(10)
    press()
    try await eventually("the microphone is open") { microphone.isOpen }
    wait(1)
    try await reaches("recording")
  }
  func dictate(_ samples: [Float]) async throws {
    try await hold()
    microphone.send(samples)
    release()
  }

  // MARK: what it does

  var status: [String: JSONValue] {
    let file = folder.home.appendingPathComponent("run/status.json")
    guard let json = try? String(contentsOf: file, encoding: .utf8), case .object(let status)? = try? JSONValue(json: json)
    else { return [:] }
    return status
  }
  func reaches(_ state: String) async throws { try await eventually(state) { status["state"] == .text(state) } }
  func rows() throws -> [History.Record] { try History(in: folder, version: "").records() }
  func expect(_ expected: [String: JSONValue?], _ line: SourceLocation = #_sourceLocation) throws {
    let rows = try rows()
    try #require(rows.count == 1, sourceLocation: line)
    for (name, value) in expected { #expect(rows[0][name] == value, "\(name)", sourceLocation: line) }
  }
}

private func eventually(_ what: String, _ line: SourceLocation = #_sourceLocation, _ isSo: () async throws -> Bool) async throws {
  let end = Date() + 20
  while try await !isSo() {
    try #require(Date() < end, "never: \(what)", sourceLocation: line)
    try await Task.sleep(for: .milliseconds(2))
  }
}

private func withDesk(_ body: (Desk) async throws -> Void) async throws {
  let home = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-\(UUID().uuidString.prefix(8))", isDirectory: true)
  try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: home) }
  try await body(Desk(StoreFolder(environment: ["V2T_HOME": home.path])))
}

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
      desk.release()
      try await desk.reaches("idle")
      #expect(desk.mac.pasted == [text(1...23).replacingOccurrences(of: "so", with: "So")])
      let asked = await desk.cleaner.asked
      #expect(asked.joined(separator: " ") == text(1...23), "nothing is cleaned twice")
      // two pieces of eight sentences; the one that ends a piece may yet go on
      try desk.expect(["streamed": true, "cleaned_while_recording": 150, "raw": .text(text(1...23))])
    }
  }

  @Test func recordsHandsFreeAfterTwoTapsAndForgetsASingleOne() async throws {
    try await withDesk { desk in
      desk.tap()
      try await eventually("the first tap is over") { desk.microphone.openAfterStops == [0.4] }
      #expect(desk.status["state"] == "idle" || desk.status == [:])
      desk.press()
      try await eventually("the microphone is open") { desk.microphone.isOpen }
      desk.microphone.send(speech(1...1))
      desk.wait(0.1)
      desk.release()
      try await desk.reaches("recording")
      #expect(desk.status["hands_free"] == true)
      desk.microphone.send(speech(2...2))
      desk.wait(5)
      desk.tap()
      try await desk.reaches("idle")
      try desk.expect(["trigger": "latched", "raw": .text(text(1...2))])
    }
  }

  @Test func escapeCancelsAndUndoGoesOnWithWhatWasSaid() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      desk.escape()
      try await desk.reaches("cancelled")
      #expect(!desk.microphone.isOpen && desk.mac.events == ["resume music"])
      desk.release()

      desk.undo()
      try await desk.reaches("recording")
      #expect(desk.status["hands_free"] == true)
      desk.microphone.send(speech(2...2))
      desk.tap()
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(text(1...2)), "outcome": "pasted"])
      #expect(desk.mac.pasted.count == 1)
    }
  }

  @Test func aCancelledOneIsForgottenAfterAWhile() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      desk.escape()
      try await desk.reaches("cancelled")
      desk.release()
      desk.wait(6)
      try await desk.reaches("idle")
      desk.undo()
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
      let tell = desk.escape(isLate: isLate)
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
      desk.escape()
      try await desk.reaches("cancelled")
      await desk.speechGate.open()
      try await desk.dictate(speech(2...2))
      try await desk.reaches("idle")
      try desk.expect(["raw": .text(text(2...2))])
      #expect(await desk.cleaner.asked == [text(2...2)])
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
      await speech.open()
      try await desk.reaches("loading-cleanup")
      await cleanup.open()
      try await desk.reaches("idle")
      #expect(desk.mac.pasted.count == 1 && desk.status["cleanup_loading"] == false)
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

  @Test func sendsTheUserToSettingsOnceForAMicrophoneThatGivesNothing() async throws {
    try await withDesk { desk in
      desk.microphone.fail("no access")
      desk.wait(10)
      desk.press()
      try await desk.reaches("error")
      #expect(
        desk.status["error"]
          == "Microphone unavailable: no access. If you just granted Microphone permission, restart v2t.")
      desk.wait(1)
      desk.release()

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

  @Test func saysWhichMicrophoneTookOver() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.move(to: "MacBook Pro Microphone")
      try await eventually("the notice") { desk.status["notice"] == "Switched to MacBook Pro Microphone" }
      desk.microphone.send(speech(1...1))
      desk.release()
      try await desk.reaches("idle")
      try desk.expect(["device": "Studio Display", "input_switched_to": "MacBook Pro Microphone"])
    }
  }

  @Test func keepsNothingAndTouchesNothingWhereTheSettingsSaySo() async throws {
    try await withDesk { desk in
      var settings = Settings()
      (settings.saveHistory, settings.keepLastAudio, settings.favourDictionary, settings.pauseMusic) = (false, false, false, true)
      try "Qwen\n".write(to: desk.folder.dictionary, atomically: true, encoding: .utf8)
      _ = try Recordings(in: desk.folder).keep([0.1], from: Date(), count: 1)
      desk.use(desk.equipment(settings))
      desk.mac.bringToFront("Terminal")
      try await desk.dictate(speech(1...1))
      try await desk.reaches("idle")
      #expect(desk.mac.pasted == [text(1...1)], "nothing is cleaned in a terminal")
      #expect(try desk.rows().isEmpty && Recordings(in: desk.folder).all().isEmpty)
      #expect(await desk.listener.favoured == [])
      #expect(desk.mac.events == ["pause music", "resume music"])
    }
  }

  @Test func finishesARecordingWithTheModelsItBeganWith() async throws {
    try await withDesk { desk in
      try await desk.hold()
      desk.microphone.send(speech(1...1))
      var settings = Settings()
      settings.cleanupEnabled = false
      desk.use(desk.equipment(settings, speech: Task { throw Failed(description: "gone") }))
      desk.release()
      try await desk.reaches("idle")
      try desk.expect(["outcome": "pasted", "processing_mode": "cleanup"])
      #expect(desk.status["cleanup"] == "off")
      try await desk.dictate(speech(2...2))
      try await desk.reaches("error")
    }
  }

  @Test func givesALevelEvery20MillisecondsWhileItShows() {
    let take = Take(1, app: nil), block = [Float](repeating: 0.5, count: 160)
    #expect(take.hear(block) == nil && take.hear(block) == nil)
    take.facts.isShown = true
    #expect(take.hear([0.25, -0.25] + [Float](repeating: 0, count: 158)) == nil)
    #expect(take.hear(block) == 0.5)
    #expect(take.hear([Float](repeating: 0, count: 320)) == 0)
    #expect(take.audio().count == 960 && take.audio(from: 950).count == 10 && take.audio(from: 2000) == [])
  }
}
