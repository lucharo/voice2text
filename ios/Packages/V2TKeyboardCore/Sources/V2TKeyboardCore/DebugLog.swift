import CoreGraphics
import Foundation

/// One field of a debug log event, written as JSON.
public enum LogValue: Sendable, Equatable {
  case s(String)
  case i(Int)
  case d(Double)
  case b(Bool)
  /// A point in keyboard coordinates, written as [x, y] to 0.1 pt.
  case pt(CGPoint)
  case list([LogValue])
  case obj([LogField])
  case null
}

/// A named field; events keep their fields in order, so lines read the same way every time.
public struct LogField: Sendable, Equatable {
  public let name: String
  public let value: LogValue
  public init(_ name: String, _ value: LogValue) {
    self.name = name
    self.value = value
  }
}

/// Shared Clear-log generation counter, so events recorded before Clear are dropped without comparing wall clocks (#171).
/// Production backs this with the App Group's `UserDefaults` (`UserDefaultsClearGeneration`); unit tests use an
/// in-memory counter (`InMemoryClearGeneration`) so no preference plists are created.
public protocol ClearGeneration: AnyObject, Sendable {
  /// The current generation; read on every `log()` call, so it must stay in-memory fast.
  var current: Int { get }
  /// Records a newer generation (monotonically non-decreasing).
  func advance(to generation: Int)
}

/// Thread-safe in-memory generation counter for tests and single-process logs.
public final class InMemoryClearGeneration: ClearGeneration, @unchecked Sendable {
  private let lock = NSLock()
  private var value: Int

  public init(_ initial: Int = 0) { self.value = max(0, initial) }

  public var current: Int {
    lock.lock()
    defer { lock.unlock() }
    return value
  }

  public func advance(to generation: Int) {
    lock.lock()
    if generation > value { value = generation }
    lock.unlock()
  }
}

/// App Group `UserDefaults`-backed generation counter shared between the app (Clear log) and the keyboard (`log()`).
public final class UserDefaultsClearGeneration: ClearGeneration, @unchecked Sendable {
  public static let defaultKey = "keyboardDebugLogGeneration"
  private let lock = NSLock()
  public let defaults: UserDefaults
  public let key: String

  public init(defaults: UserDefaults, key: String = UserDefaultsClearGeneration.defaultKey) {
    self.defaults = defaults
    self.key = key
  }

  public var current: Int { defaults.integer(forKey: key) }

  public func advance(to generation: Int) {
    lock.lock()
    if generation > defaults.integer(forKey: key) { defaults.set(generation, forKey: key) }
    lock.unlock()
  }
}

/// Default per-directory counters when callers omit an explicit `ClearGeneration` (single-process tests, local fallback).
private final class DirectoryGenerations: @unchecked Sendable {
  private let lock = NSLock()
  private var stores: [URL: InMemoryClearGeneration] = [:]

  func store(for directory: URL) -> InMemoryClearGeneration {
    let key = directory.standardizedFileURL
    lock.lock()
    defer { lock.unlock() }
    if let existing = stores[key] { return existing }
    let created = InMemoryClearGeneration(KeyboardDebugLog.readGeneration(in: key))
    stores[key] = created
    return created
  }
}

/// The opt-in keyboard debug log (#162): every touch, key, swipe, suggestion and correction as one JSON line,
/// for working out where the keyboard gets typing wrong. Off unless the app's switch is on, and it switches
/// itself off at the deadline the app set (24 hours after it was turned on).
///
/// The hot path is cheap: `log` appends the event to an in-memory buffer under a lock and returns. The buffer is
/// encoded and appended to the file on a background queue once it holds 64 events or a second after the first
/// one, so a key costs no file access. Each write opens and closes the file, so the app can clear it at any time.
/// Past `maxFileBytes` the file moves to `keyboard.1.jsonl` (replacing the one before), so the log never holds
/// more than twice that.
public final class KeyboardDebugLog: @unchecked Sendable {
  public static let fileName = "keyboard.jsonl"
  public static let rotatedName = "keyboard.1.jsonl"
  /// Written by `clear`: the generation number of the last Clear log (#171). Events from an earlier generation
  /// that the keyboard still holds in memory or in its write queue are dropped rather than written to a fresh file.
  public static let clearedName = "cleared"
  /// 4 MB a file, about 40,000 events; two files at most.
  public static let defaultMaxFileBytes = 4 << 20
  private static let defaultGenerations = DirectoryGenerations()

  public let directory: URL
  public let maxFileBytes: Int
  public let generation: any ClearGeneration
  /// Seconds on the same clock as UITouch timestamps and CACurrentMediaTime (system uptime).
  public let clock: @Sendable () -> TimeInterval
  /// The log's clock unless a test passes its own: system uptime, which the app's typing exercise uses too.
  public static let systemClock: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  public typealias Scheduler = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
  /// The default flush timer on a background utility queue.
  public static let defaultScheduler: Scheduler = { delay, work in
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
  }
  let flushCount: Int
  let flushDelay: TimeInterval
  private let schedule: Scheduler

  private let lock = NSLock()
  private var pending: [Pending] = []
  private var flushScheduled = false
  private var started = false
  private var deadline: TimeInterval = 0
  /// Set while the field is one the log never records (a password or card field), or by the keyboard otherwise.
  private var suspended = false
  private let queue = DispatchQueue(label: "v2t.keyboard-log", qos: .utility)

  private struct Pending {
    /// Seconds of uptime.
    let t: TimeInterval
    /// Clear-log generation when the event was recorded, compared with the cleared generation on write.
    let generation: Int
    let event: String
    let fields: [LogField]
  }

  public init(directory: URL, maxFileBytes: Int = KeyboardDebugLog.defaultMaxFileBytes, flushCount: Int = 64,
              flushDelay: TimeInterval = 1, clock: @escaping @Sendable () -> TimeInterval = KeyboardDebugLog.systemClock,
              schedule: @escaping Scheduler = KeyboardDebugLog.defaultScheduler,
              generation: (any ClearGeneration)? = nil) {
    self.directory = directory
    self.maxFileBytes = maxFileBytes
    self.flushCount = flushCount
    self.flushDelay = flushDelay
    self.clock = clock
    self.schedule = schedule
    let store = generation ?? Self.defaultGenerations.store(for: directory)
    store.advance(to: Self.readGeneration(in: directory))
    self.generation = store
  }

  /// True while events are recorded: started, before the deadline, and not suspended.
  public var isOn: Bool {
    lock.lock()
    defer { lock.unlock() }
    return started && !suspended && clock() < deadline
  }

  /// Starts recording until `until` (a wall-clock time, as the app stores it). A time already past leaves it off.
  /// Calling it again with the same deadline changes nothing.
  public func start(until: Date, now: Date = Date()) {
    generation.advance(to: Self.readGeneration(in: directory))
    let remaining = until.timeIntervalSince(now)
    lock.lock()
    let wasOn = started
    started = remaining > 0
    deadline = clock() + remaining
    lock.unlock()
    if wasOn && remaining <= 0 { flush() }
  }

  /// Stops recording and writes what is buffered.
  public func stop() {
    lock.lock()
    started = false
    lock.unlock()
    flush()
  }

  /// Pauses recording without forgetting the deadline (a password field), or resumes it.
  public func suspend(_ on: Bool) {
    lock.lock()
    suspended = on
    lock.unlock()
  }

  /// Records one event, at `t` (seconds of uptime, a touch's own timestamp) or now. Pass `generation` when an
  /// asynchronous completion (such as a swipe decode) logs an event that began earlier, so Clear log running
  /// meanwhile drops it instead of stamping the newer generation (#171). Does nothing while off.
  public func log(_ event: String, _ fields: [LogField] = [], at t: TimeInterval? = nil, generation explicitGeneration: Int? = nil) {
    let gen = explicitGeneration ?? self.generation.current
    lock.lock()
    guard started, !suspended else { lock.unlock(); return }
    let now = clock()
    if now >= deadline {
      // the 24 hours are up: one last line says so, then nothing more
      started = false
      pending.append(Pending(t: now, generation: gen, event: "auto-off", fields: []))
      lock.unlock()
      flush()
      return
    }
    pending.append(Pending(t: t ?? now, generation: gen, event: event, fields: fields))
    let full = pending.count >= flushCount
    let schedule = !full && !flushScheduled
    if schedule { flushScheduled = true }
    lock.unlock()
    if full {
      flush()
    } else if schedule {
      self.schedule(flushDelay) { [weak self] in self?.flush() }
    }
  }

  /// Waits for already-queued writes to reach disk without flushing buffered events (tests).
  func waitForWrites() {
    queue.sync {}
  }

  /// Hands what is buffered to the writer; `wait` blocks until it is on disk (tests, the keyboard closing).
  public func flush(wait: Bool = false) {
    // taken and queued under one lock, so batches reach the writer in the order they were taken, whoever
    // flushes (a full buffer, the timer, the keyboard closing), and each stays at most flushCount events
    lock.lock()
    flushScheduled = false
    let batch = pending
    pending = []
    if !batch.isEmpty { queue.async { self.write(batch) } }
    lock.unlock()
    if wait { queue.sync {} }
  }

  private func write(_ batch: [Pending]) {
    guard !batch.isEmpty else { return }
    // Clear log and Export (in the app) and this write (in the keyboard) take turns on the folder, so a clear
    // never lands between reading its marker and appending, and an export never sees a rotation half done
    Self.coordinate(directory, writing: true) { appendCoordinated(batch) }
  }

  private func appendCoordinated(_ batch: [Pending]) {
    // events from before the app's last Clear log stay cleared, regardless of wall-clock jumps (#171)
    let cleared = max(Self.readGeneration(in: directory), generation.current)
    generation.advance(to: cleared)
    var out = ""
    out.reserveCapacity(batch.count * 96)
    for p in batch where p.generation >= cleared {
      out += "{\"t\":"
      Self.number(p.t * 1000, decimals: 1, into: &out)
      out += ",\"e\":"
      Self.string(p.event, into: &out)
      for f in p.fields {
        out += ","
        Self.string(f.name, into: &out)
        out += ":"
        Self.value(f.value, into: &out)
      }
      out += "}\n"
    }
    guard !out.isEmpty else { return }
    let fm = FileManager.default
    try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appending(path: Self.fileName)
    if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil) }
    guard let h = try? FileHandle(forWritingTo: file) else { return }
    let size = (try? h.seekToEnd()) ?? 0
    try? h.write(contentsOf: Data(out.utf8))
    try? h.close()
    if Int(size) + out.utf8.count > maxFileBytes {
      let rotated = directory.appending(path: Self.rotatedName)
      try? fm.removeItem(at: rotated)
      try? fm.moveItem(at: file, to: rotated)
    }
  }

  /// Reads the persisted Clear-log generation from `directory/cleared`; returns 0 when absent or legacy (a
  /// floating-point Unix timestamp written before #171).
  public static func readGeneration(in directory: URL) -> Int {
    guard let raw = try? String(contentsOf: directory.appending(path: clearedName), encoding: .utf8)
      .trimmingCharacters(in: .whitespacesAndNewlines),
      let gen = Int(raw), gen >= 0 else { return 0 }
    return gen
  }

  // MARK: files, for the app

  /// The log's files that exist: the keyboard's, oldest first, then the typing exercise's (`TypingExerciseLog`),
  /// so Export, the size shown and Clear log take both.
  public static func files(in directory: URL) -> [URL] {
    [rotatedName, fileName, TypingExerciseLog.rotatedName, TypingExerciseLog.fileName].map { directory.appending(path: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
  }

  /// Bytes on disk.
  public static func size(in directory: URL) -> Int {
    files(in: directory).reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
  }

  public static func clear(in directory: URL, generation: (any ClearGeneration)? = nil) {
    let store = generation ?? defaultGenerations.store(for: directory)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    coordinate(directory, writing: true) {
      let next = max(readGeneration(in: directory), store.current) + 1
      // advance the shared counter first, so events recorded after Clear carry `next`
      store.advance(to: next)
      try? String(next).write(to: directory.appending(path: clearedName), atomically: true, encoding: .utf8)
      for f in files(in: directory) { try? FileManager.default.removeItem(at: f) }
    }
  }

  /// The files joined, the keyboard's oldest first and the exercise's after them: what Export shares, read while the keyboard cannot rotate them.
  public static func merged(in directory: URL) throws -> Data {
    var result: Result<Data, Error> = .success(Data())
    coordinate(directory, writing: false) {
      result = Result { try files(in: directory).reduce(into: Data()) { $0.append(try Data(contentsOf: $1)) } }
    }
    return try result.get()
  }

  /// Copies the log's files into `destination` with writers held off, as `merged` reads them; throws if any fails.
  public static func copy(in directory: URL, to destination: URL) throws {
    var result: Result<Void, Error> = .success(())
    coordinate(directory, writing: false) {
      result = Result {
        for f in files(in: directory) { try FileManager.default.copyItem(at: f, to: destination.appending(path: f.lastPathComponent)) }
      }
    }
    try result.get()
  }

  /// Runs `body` with the folder to itself across processes (NSFileCoordinator, as PersonalDictionary does for the
  /// dictionary): writers one at a time, readers apart from writers. Without a coordinator it runs anyway.
  static func coordinate(_ directory: URL, writing: Bool, _ body: () -> Void) {
    var error: NSError?
    var ran = false
    if writing {
      NSFileCoordinator().coordinate(writingItemAt: directory, options: .forMerging, error: &error) { _ in ran = true; body() }
    } else {
      NSFileCoordinator().coordinate(readingItemAt: directory, options: [], error: &error) { _ in ran = true; body() }
    }
    if !ran { body() }
  }


  // MARK: helpers

  /// At most `limit` points spread evenly along the trace, the first and last kept.
  public static func sample(_ points: [CGPoint], limit: Int) -> [CGPoint] {
    guard points.count > limit, limit >= 2 else { return points }
    return (0..<limit).map { points[Int((Double($0) * Double(points.count - 1) / Double(limit - 1)).rounded())] }
  }

  // MARK: JSON

  static func value(_ v: LogValue, into out: inout String) {
    switch v {
    case .s(let s): string(s, into: &out)
    case .i(let i): out += String(i)
    case .d(let d): number(d, decimals: 3, into: &out)
    case .b(let b): out += b ? "true" : "false"
    case .pt(let p):
      out += "["
      number(Double(p.x), decimals: 1, into: &out)
      out += ","
      number(Double(p.y), decimals: 1, into: &out)
      out += "]"
    case .list(let l):
      out += "["
      for (i, x) in l.enumerated() {
        if i > 0 { out += "," }
        value(x, into: &out)
      }
      out += "]"
    case .obj(let fields):
      out += "{"
      for (i, f) in fields.enumerated() {
        if i > 0 { out += "," }
        string(f.name, into: &out)
        out += ":"
        value(f.value, into: &out)
      }
      out += "}"
    case .null: out += "null"
    }
  }

  static func number(_ d: Double, decimals: Int, into out: inout String) {
    guard d.isFinite else { out += "null"; return }
    let scale = pow(10, Double(decimals)), r = (d * scale).rounded() / scale
    if r == r.rounded(), abs(r) < 1e15 { out += String(Int(r)) } else { out += String(r) }
  }

  static func string(_ s: String, into out: inout String) {
    out += "\""
    for u in s.unicodeScalars {
      switch u {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      case _ where u.value < 0x20: out += String(format: "\\u%04x", u.value)
      default: out.unicodeScalars.append(u)
      }
    }
    out += "\""
  }
}
