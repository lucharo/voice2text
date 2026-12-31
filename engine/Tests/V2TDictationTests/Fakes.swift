import Foundation
import Testing
import V2TCleanup
import V2TCore
import V2TPieces

@testable import V2TDictation
@testable import V2TStore

/// Holds whoever waits until it is opened.
actor Gate {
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

struct Failed: LocalizedError, CustomStringConvertible {
  let description: String
  var errorDescription: String? { description }
}

/// What the user says: sentence `n` is a second of a hum at a level of its own, then a pause.
func speech(_ sentences: ClosedRange<Int>) -> [Float] {
  sentences.flatMap { n in
    (0..<16_000).map { $0 % 2 == 0 ? level(n) : -level(n) } + [Float](repeating: 0, count: 3200)
  }
}
func level(_ n: Int) -> Float { 0.1 + Float(n) / 100 }
/// The one that says the wake phrase.
let wakePhrase = -3
/// The one with quotation marks said aloud, and those that open and close a long quotation.
let quoting = -2, opening = -1, closing = -4
func sentence(_ n: Int) -> String {
  switch n {
  case wakePhrase: "dictate,"
  case quoting: "so this is the quote unquote quick fix."
  case opening: "so she said quote it goes on."
  case closing: "it ends here unquote."
  default: "so this is sentence \(n) of all the ones said."
  }
}
func text(_ sentences: ClosedRange<Int>) -> String { sentences.map(sentence).joined(separator: " ") }

/// Writes down what `speech` says.
actor Listener: SpeechModel {
  nonisolated let cutter = PieceCutter.mac, gate: Gate
  private(set) var favoured: [String] = [], asked = 0, answered = 0
  init(_ gate: Gate) { self.gate = gate }

  func favour(_ terms: [String]) { favoured = terms }
  func transcribe(_ samples: [Float]) async throws -> String {
    asked += 1
    await gate.pass()
    defer { answered += 1 }
    var said: [Int] = [], wasQuiet = true
    for sample in samples {
      if wasQuiet, abs(sample) > 0.05 { said.append(Int(((abs(sample) - 0.1) * 100).rounded())) }
      wasQuiet = abs(sample) <= 0.05
    }
    return said.map(sentence).joined(separator: " ")
  }
}

/// Starts each sentence with a capital, and drops "unquote" as v2t's own model does.
actor Cleaner: CleanupModel {
  private(set) var asked: [String] = [], vocabulary: [String] = []
  func reply(to chunk: String, mode: CleanupMode, vocabulary: [String]) -> CleanupReply {
    asked.append(chunk)
    self.vocabulary = vocabulary
    return CleanupReply(chunk.replacingOccurrences(of: "so this", with: "So this").replacingOccurrences(of: " unquote", with: ""))
  }
}

final class Microphone: AudioInput, @unchecked Sendable {
  private let lock = NSLock()
  private var name: String
  private var hear: (@Sendable ([Float]) -> Void)?, switched: (@Sendable (String?) -> Void)?
  private var problem: String?, failures = 0, starts = 0, stops: [Double] = [], uses: [String] = [], other: String?

  init(_ name: String = "Studio Display") { self.name = name }

  var isOpen: Bool { lock.withLock { hear != nil } }
  var openAfterStops: [Double] { lock.withLock { stops } }
  /// How often v2t has asked it to start.
  var startsAsked: Int { lock.withLock { starts } }
  /// Fails the next `times` starts, or every one.
  func fail(_ problem: String?, times: Int = .max) { lock.withLock { (self.problem, failures) = (problem, times) } }

  func start(hear: @escaping @Sendable ([Float]) -> Void, switched: @escaping @Sendable (String?) -> Void) throws -> String {
    try lock.withLock {
      starts += 1
      if let problem, failures > 0 {
        failures -= 1
        throw Failed(description: problem)
      }
      (self.hear, self.switched) = (hear, switched)
      return name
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
  var used: [String] { lock.withLock { uses } }
  func use(_ microphone: String) { lock.withLock { uses.append(microphone) } }
  func standIn() -> String? { lock.withLock { other } }
  func miss(insteadOf name: String?) { lock.withLock { other = name } }
  /// Another is there from its next start on.
  func become(_ name: String) { lock.withLock { self.name = name } }
  func move(to name: String?) { lock.withLock { switched }?(name) }
}

final class Mac: Desktop, @unchecked Sendable {
  let gate = Gate(open: true)
  private let lock = NSLock()
  private var texts: [String] = [], log: [String] = [], asked = 0, declined = 0, call = (isOn: false, checks: 0)
  private var front = FrontApp(name: "Notes", bundle: "com.apple.Notes"), problem: String?

  var pasted: [String] { lock.withLock { texts } }
  var events: [String] { lock.withLock { log } }
  /// Pastes begun, and those that were wanted no more.
  var pastes: (begun: Int, declined: Int) { lock.withLock { (asked, declined) } }
  func bringToFront(_ name: String) { lock.withLock { front = FrontApp(name: name, bundle: nil) } }
  func failToPaste(_ problem: String) { lock.withLock { self.problem = problem } }

  /// How often v2t has asked about a call.
  var callChecks: Int { lock.withLock { call.checks } }
  func call(_ isOn: Bool) { lock.withLock { call.isOn = isOn } }

  func isInCall() -> Bool {
    lock.withLock {
      call.checks += 1
      return call.isOn
    }
  }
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
  func settle() { add("settle") }
  private func add(_ event: String) { lock.withLock { log.append(event) } }
}

/// A user with a finger on the hotkey, and a clock of their own.
final class Hand: HotkeySource, @unchecked Sendable {
  var send: @Sendable (DictationCommand) -> Void = { _ in }
  /// Whether macOS lets it hear the keys.
  var isAllowed = true
  private let lock = NSLock()
  private var keys: DictationKeys, now = 100.0, isHeard = false

  init(_ hotkey: Hotkey) { keys = DictationKeys(hotkey: hotkey) }

  private func key(_ kind: KeyEvent.Kind, _ code: Int, _ flags: UInt64 = 0) -> [DictationCommand] {
    lock.withLock { keys.handle(KeyEvent(kind, code: code, flags: flags, isRepeat: false, at: now)).commands }
  }
  private func perform(_ commands: [DictationCommand]) { for command in commands { send(command) } }

  func press() { perform(key(.modifier, 63, 1 << 23)) }
  func release() { perform(key(.modifier, 63)) }
  func wait(_ seconds: Double) {
    perform(
      lock.withLock {
        now += seconds
        return keys.advance(to: now)
      })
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

  // MARK: HotkeySource

  var isListening: Bool { lock.withLock { isHeard } }
  var hotkey: Hotkey { lock.withLock { keys.hotkey } }
  func start() -> Bool {
    lock.withLock {
      isHeard = isAllowed
      return isAllowed
    }
  }
  func stop() { lock.withLock { isHeard = false } }
  func keepOn() -> Bool { lock.withLock { isAllowed } }
  func use(_ hotkey: Hotkey) { lock.withLock { keys.use(hotkey) } }
  func undo() { perform(lock.withLock { keys.undo(at: now) }) }
  func wake() -> Bool {
    let commands = lock.withLock { keys.wake(at: now) }
    perform(commands)
    return !commands.isEmpty
  }
  func fallSilent(_ id: Int) { perform(lock.withLock { keys.fallSilent(id, at: now) }) }
  func end(_ id: Int) -> Bool { lock.withLock { keys.end(id) } }
}

/// v2t from the keys to the paste, with a made-up microphone, models and Mac, and files in a folder of its own.
final class Desk: @unchecked Sendable {
  let folder: StoreFolder, microphone = Microphone(), ownMicrophone = Microphone("MacBook Pro Microphone"), mac = Mac()
  let speechGate = Gate(open: true), listener: Listener, cleaner = Cleaner()
  let hand = Hand(.modifier("fn"))
  private(set) var recorder: Recorder!

  /// `isBare`: without a recorder, for an engine that has its own.
  init(_ folder: StoreFolder, isBare: Bool = false) {
    self.folder = folder
    listener = Listener(speechGate)
    if isBare { return }
    recorder = Recorder(
      equipment(), in: folder, version: "1.2.3", microphone: microphone, ownMicrophone: ownMicrophone, desktop: mac
    ) { [hand] in hand }
    hand.send = { [recorder] in recorder!.perform($0) }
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
  func whenDone(_ action: @escaping @Sendable () -> Void) { recorder.whenDone(action) }
  func finish() async { await recorder.finish() }

  /// Holds the hotkey until the recording shows.
  func hold() async throws {
    hand.wait(10)
    hand.press()
    try await eventually("the microphone is open") { microphone.isOpen }
    hand.wait(1)
    try await reaches("recording")
  }
  func dictate(_ samples: [Float]) async throws {
    try await hold()
    microphone.send(samples)
    hand.release()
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

func eventually(_ what: String, _ line: SourceLocation = #_sourceLocation, _ isSo: () async throws -> Bool) async throws {
  let end = Date() + 20
  while try await !isSo() {
    try #require(Date() < end, "never: \(what)", sourceLocation: line)
    try await Task.sleep(for: .milliseconds(2))
  }
}

/// What `work` gives, waited for as long as `eventually` waits.
@discardableResult
func inTime<Value: Sendable>(_ what: String, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
  let ending = Ending<Value>()
  Task {
    let result: Result<Value, any Error>
    do { result = .success(try await work()) } catch { result = .failure(error) }
    await ending.set(result)
  }
  try await eventually(what) { await ending.result != nil }
  return try await ending.result!.get()
}
private actor Ending<Value: Sendable> {
  private(set) var result: Result<Value, any Error>?
  func set(_ result: Result<Value, any Error>) { self.result = result }
}

/// `before`: what is in its folder as v2t starts.
func withDesk(isBare: Bool = false, before: (StoreFolder) throws -> Void = { _ in }, _ body: (Desk) async throws -> Void) async throws {
  let home = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-\(UUID().uuidString.prefix(8))", isDirectory: true)
  try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: home) }
  let folder = StoreFolder(environment: ["V2T_HOME": home.path])
  try before(folder)
  try await body(Desk(folder, isBare: isBare))
}
