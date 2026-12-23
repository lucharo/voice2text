import AVFoundation
import Foundation

/// UI tests only (V2T_FIXTURE_AUDIO): "records" a synthetic clip instead of the microphone, so a Simulator
/// run never captures the room around the Mac. The clip is 16 kHz mono 32-bit float WAV made by setup.sh
/// with macOS `say`.
final class FixtureAudio: AudioSource, @unchecked Sendable {
  private let samples: [Float]
  private let lock = NSLock()
  private var choice: MicrophoneChoice = Settings.shared.microphoneChoice
  private(set) var running = false
  init?(path: String) {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
          let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: buf)) != nil, let ch = buf.floatChannelData else { return nil }
    samples = Array(UnsafeBufferPointer(start: ch[0], count: Int(buf.frameLength)))
  }
  private var began: Date?
  /// V2T_FIXTURE_MIC_FAILS: the microphone refuses to start, as when another app holds it; "denied", as when the user
  /// has turned it off for v2t.
  private let failure = ProcessInfo.processInfo.environment["V2T_FIXTURE_MIC_FAILS"]
  private var fails: Bool { failure != nil }
  var permission: AVAudioApplication.recordPermission { failure == "denied" ? .denied : .granted }
  func warmUp() throws {
    if fails { throw NSError(domain: "FixtureAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "microphone unavailable (test)"]) }
    lock.lock(); choice = Settings.shared.microphoneChoice; lock.unlock()
    running = true
  }
  func switchMicrophone(to newChoice: MicrophoneChoice) throws {
    if fails { throw NSError(domain: "FixtureAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "microphone unavailable (test)"]) }
    lock.lock(); choice = newChoice; lock.unlock()
  }
  /// Fixed names per choice, so UI tests check both initial mic display and live mid-dictation switching (#248).
  var microphone: Microphone? {
    guard running || began != nil else { return nil }
    lock.lock(); let c = choice; lock.unlock()
    return Microphone(name: c == .connected ? "Test headset" : "Test clip")
  }
  func coolDown() { running = false }
  func begin() {
    lock.lock(); choice = Settings.shared.microphoneChoice; lock.unlock()
    began = Date()
  }
  func end() -> [Float] { began = nil; return samples }
  /// The part of the clip a microphone would have delivered by now.
  func captured(from offset: Int) -> [Float] {
    guard let began else { return [] }
    let end = min(samples.count, Int(Date().timeIntervalSince(began) * 16_000))
    return offset < end ? Array(samples[max(0, offset)..<end]) : []
  }
  /// The clip's level at the time since begin(), looping, so the keyboard's waveform moves in UI tests.
  var level: Float {
    guard let began, !samples.isEmpty else { return 0 }
    let at = Int(Date().timeIntervalSince(began) * 16_000) % samples.count
    let window = samples[at..<min(samples.count, at + 800)]
    return (window.reduce(0) { $0 + $1 * $1 } / Float(max(1, window.count))).squareRoot()
  }
}
