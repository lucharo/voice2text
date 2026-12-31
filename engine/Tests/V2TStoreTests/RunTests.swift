import Foundation
import Testing

@testable import V2TStore

#if canImport(Glibc)
  import Glibc
#endif

/// `seconds` of a hum: `level` and minus `level` in turn, so its RMS and peak are both `level`.
private func hum(_ level: Float, _ seconds: Double) -> [Float] {
  (0..<Int((seconds * 16_000).rounded())).map { $0 % 2 == 0 ? level : -level }
}

@Test func measuresHowMuchOfARecordingIsAsLoudAsSpeech() {
  let half = AudioLevels(hum(0, 1) + hum(0.5, 1))
  #expect(half.record == ["rms": 0.35355, "peak": 0.5, "zero_frac": 0.5, "loud_frac": 0.5])
  #expect(AudioLevels(hum(0, 1) + hum(0.5, 0.2) + hum(0, 1)).speech == 0, "a click")
  #expect(AudioLevels(hum(0, 0.7) + hum(0.5, 0.3)).speech == 0.3, "up to the very end")
  #expect(AudioLevels(hum(0.009, 1)).speech == 0)
  #expect(AudioLevels(hum(0.5, 0.05)).speech == 0 && AudioLevels([]).zeros == 1)
  #expect(AudioLevels(hum(0, 1)).isDead && AudioLevels([]).isDead && !AudioLevels(hum(0.0002, 1)).isDead)
}

@Test func warnsOfAMicrophoneThatHeardNoSpeech() {
  let quiet = AudioLevels(hum(0.004, 10))
  #expect(
    quiet.warning(seconds: 12.4, microphone: "AirPods")
      == "Near-silent audio from AirPods: speech-level sound in 0% of 12s (peak 0.00). Check System Settings → Sound → Input.")
  #expect(quiet.warning(seconds: 1, microphone: nil)?.hasPrefix("Near-silent audio: ") == true)
  #expect(quiet.warning(seconds: 0.9, microphone: nil) == nil)
  #expect(AudioLevels(hum(0, 10)).warning(seconds: 10, microphone: nil) == nil, "a dead one is an error, not a warning")
  #expect(AudioLevels(hum(0, 9.7) + hum(0.1, 0.3)).warning(seconds: 10, microphone: nil) == nil)
}

@Test func keepsTheNewestRecordingsByTimeAndHistoryRow() throws {
  try withStore { folder in
    let recordings = Recordings(in: folder), date = Date(timeIntervalSince1970: 1_796_580_576)
    let run = folder.home.appendingPathComponent("run"), last = run.appendingPathComponent("last-recording.wav")
    func names() -> [String] { recordings.all().map(\.lastPathComponent) }

    let first = try #require(try recordings.keep([0, 0.5, -0.5, 2, -2], from: date, count: 3))
    #expect(names() == ["2026-12-06T18-09-36Z.wav"])
    try recordings.name(first, after: 12)
    _ = try recordings.keep([0.1], from: date, count: 3)
    _ = try recordings.keep([0.2], from: date, count: 3)
    #expect(names() == ["2026-12-06T18-09-36Z.wav", "2026-12-06T18-09-36Z_2.wav", "2026-12-06T18-09-36Z-12.wav"])
    try recordings.name(run.appendingPathComponent("recordings/2026-12-06T18-09-36Z_2.wav"), after: 113)
    let newest = try #require(try recordings.keep([0.3], from: date + 1, count: 3))
    #expect(names() == ["2026-12-06T18-09-36Z-12.wav", "2026-12-06T18-09-36Z-113.wav", "2026-12-06T18-09-37Z.wav"])
    #expect(try Data(contentsOf: last) == Data(contentsOf: newest))
    for (file, mode) in [(newest, 0o600), (last, 0o600), (run.appendingPathComponent("recordings"), 0o700)] {
      #expect(try permissions(file) == mode, "\(file.lastPathComponent)")
    }

    _ = try recordings.keep([0.4], from: date + 2, count: 1)
    #expect(names() == ["2026-12-06T18-09-38Z.wav"])
    try recordings.name(recordings.all()[0], after: 114)
    _ = try recordings.keep([0.5], from: date + 2, count: 1)
    #expect(names() == ["2026-12-06T18-09-38Z.wav"], "the new one, though it has no row yet")
    #expect(try recordings.keep([0.6], from: date + 3, count: 0) == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: run.path) == [])
  }
}

@Test(.enabled(if: Python.path != nil)) func pythonFindsARecordingSwiftKept() throws {
  try withStore { folder in
    let recordings = Recordings(in: folder)
    try recordings.name(#require(try recordings.keep([0, 0.5, -0.5, 2, -2], from: Date(), count: 10)), after: 7)
    let read = """
      import wave
      with wave.open(str(config.recording_for_id(7))) as f:
          print(f.getparams()[:4], list(memoryview(f.readframes(9)).cast("h")))
      """
    #expect(try Python.run(read, home: folder.home) == "(1, 2, 16000, 5) [0, 16383, -16383, 32767, -32767]\n")
  }
}

@Test func saysWhatItDoesInAFileAndAtOnceToTheApp() throws {
  try withStore { folder in
    let status = LiveStatus(in: folder), file = folder.run.appendingPathComponent("status.json")
    try status.publish(["state": "recording", "pid": 12])  // with nobody listening
    #expect(try JSONValue(json: String(contentsOf: file, encoding: .utf8)) == ["state": "recording", "pid": 12])

    let app = try Listener(at: folder.run.appendingPathComponent("live.sock").path)
    try status.publish(["state": "idle", "error": "naïve"])
    status.level(0.25)
    #expect(app.next() == #"{"error":"naïve","state":"idle"}"#)
    #expect(app.next() == #"{"level":0.25}"#)

    status.clear()
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }
}

/// The Mac app's end of run/live.sock.
private final class Listener {
  private let socket: Int32

  init(at path: String) throws {
    #if canImport(Glibc)
      socket = Glibc.socket(AF_UNIX, Int32(SOCK_DGRAM.rawValue), 0)
    #else
      socket = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
    #endif
    var address = sockaddr_un(), wait = timeval(tv_sec: 5, tv_usec: 0)
    address.sun_family = sa_family_t(AF_UNIX)
    try #require(path.utf8.count < MemoryLayout.size(ofValue: address.sun_path))
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let bound = withUnsafePointer(to: address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    try #require(bound == 0)
    setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
  }

  deinit { close(socket) }

  func next() -> String {
    var bytes = [UInt8](repeating: 0, count: 2048)
    let count = recv(socket, &bytes, bytes.count, 0)
    return String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
  }
}

@Test func onlyOneEngineRuns() throws {
  try withStore { folder in
    let me = "\(ProcessInfo.processInfo.processIdentifier)"
    var first = try RunLock(in: folder)
    #expect(first != nil)
    #expect(try String(contentsOf: folder.run.appendingPathComponent("v2t.lock"), encoding: .utf8) == me)
    let second = try RunLock(in: folder)
    #expect(second == nil)
    if Python.path != nil {
      let running = try Python.run("print(config.running_pid())", home: folder.home)
      #expect(running == "\(me)\n")
    }
    first = nil
    first = try RunLock(in: folder)
    #expect(first != nil, "free again")
  }
}

@Test func startsWhileSomebodyLooksWhetherOneRuns() throws {
  try withStore { folder in
    try folder.makePrivate(folder.run)
    let look = open(folder.run.appendingPathComponent("v2t.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(flock(look, LOCK_SH | LOCK_NB) == 0)
    // a thread of its own: the other tests can keep every shared one waiting for longer than the lock is tried
    Thread.detachNewThread {
      usleep(50_000)
      close(look)
    }
    #expect(try RunLock(in: folder) != nil)
  }
}

@Test func noFirstEngineStartsWhileAnOldStatusIsDeleted() throws {
  try withStore { folder in
    RunLock.whileFree(in: folder) { Issue.record("no engine has ever run here") }
    try folder.makePrivate(folder.run)
    var isDone = false
    RunLock.whileFree(in: folder) {
      let first = try? RunLock(in: folder)
      #expect(first == nil)
      isDone = true
    }
    #expect(isDone)
  }
}

private let nullTakesAnything = {  // on the Mac it can be cut short like a file; on Linux it can not
  let null = open("/dev/null", O_RDWR)
  defer { close(null) }
  return ftruncate(null, 0) == 0
}()

@Test(.disabled(if: nullTakesAnything)) func runsOnlyWhereItCanSaySo() throws {
  try withStore { folder in
    try FileManager.default.createDirectory(at: folder.run, withIntermediateDirectories: true)
    let lock = folder.run.appendingPathComponent("v2t.lock").path
    try FileManager.default.createSymbolicLink(atPath: lock, withDestinationPath: "/dev/null")  // which keeps no process ID
    #expect(throws: POSIXError.self) { _ = try RunLock(in: folder) }
  }
}

@Test func remembersWhyItDidNotStart() throws {
  try withStore { folder in
    let file = folder.run.appendingPathComponent("last-error")
    folder.remember(problem: "it\n  broke")
    let kept = try (String(contentsOf: file, encoding: .utf8), permissions(file))
    #expect(kept == ("it broke", 0o600))
    folder.remember(problem: "")
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }
}
